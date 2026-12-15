import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:material_ui/material_ui.dart';

import '../../../state/agy_config_state.dart';
import '../../../state/plugin_detail_state.dart';
import '../../../state/plugin_marketplace_state.dart';
import '../../../state/system_state.dart';
import '../../common/brief_notice.dart';
import '../../features/agy_customizations_pages.dart';
import '../../features/plugin_brand_icon.dart';
import '../../features/plugin_detail_page.dart';
import '../../features/plugin_marketplace_view.dart';
import '../../theme/theme.dart';
import '../chat_content_opener.dart';
import 'visual_card_parser.dart';
import 'visual_charts.dart';

/// Renders an assistant markdown reply, seamlessly upgrading `agy-card` /
/// `chart` / `interactive` / `dsh-ui` fenced blocks and inline
/// `<plugin-card catalog-id="..."></plugin-card>` tags into live interactive
/// cards while keeping plain markdown replies identical to standard [GptMarkdown].
class AssistantRichContent extends StatelessWidget {
  const AssistantRichContent({
    super.key,
    required this.markdown,
    required this.style,
    required this.onLinkTap,
    required this.imageBuilder,
    this.onFillDraft,
  });

  final String markdown;
  final TextStyle style;
  final void Function(String url, String title) onLinkTap;
  final Widget Function(BuildContext, String, double?, double?) imageBuilder;
  final ValueChanged<String>? onFillDraft;

  @override
  Widget build(BuildContext context) {
    if (!containsRichReplyDirective(markdown)) {
      return SelectionArea(
        child: GptMarkdown(
          markdown,
          style: style,
          onLinkTap: onLinkTap,
          imageBuilder: imageBuilder,
        ),
      );
    }

    final segments = parseRichReplySegments(markdown);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < segments.length; i++) ...[
          if (i > 0) const SizedBox(height: 10),
          switch (segments[i]) {
            MarkdownReplySegment(:final text) => SelectionArea(
              child: GptMarkdown(
                text,
                style: style,
                onLinkTap: onLinkTap,
                imageBuilder: imageBuilder,
              ),
            ),
            VisualCardSegment(:final spec, :final isIncomplete) =>
              spec != null
                  ? VisualCardRenderer(
                      spec: spec,
                      onFillDraft: onFillDraft,
                    )
                  : _StreamingCardSkeleton(isIncomplete: isIncomplete),
            PluginCardSegment(:final catalogId) => _InlinePluginCard(
              catalogId: catalogId,
            ),
          },
        ],
      ],
    );
  }
}

class _InlinePluginCard extends ConsumerWidget {
  const _InlinePluginCard({required this.catalogId});

  final String catalogId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cleanId = catalogId.trim();
    final lowerId = cleanId.toLowerCase();
    final market = ref.watch(pluginMarketplaceProvider);
    final config = ref.watch(agyConfigProvider);
    final scheme = Theme.of(context).colorScheme;
    final dsh = DshColors.of(context);

    final catalogEntry = market.catalog
        .cast<MarketplacePluginEntry?>()
        .firstWhere(
          (e) => e?.id.toLowerCase() == lowerId,
          orElse: () => null,
        );
    final local = config.plugins.cast<AgyPluginItem?>().firstWhere(
      (p) => p?.id.toLowerCase() == lowerId,
      orElse: () => null,
    );
    final cli = market.cliInstalledById[lowerId];
    final installed = local != null || cli != null;
    final dirPath = (local?.dirPath.isNotEmpty == true
            ? local!.dirPath
            : cli?.path) ??
        '';
    final displayName = catalogEntry?.displayName ??
        (local?.name.isNotEmpty == true ? local!.name : cleanId);
    final subtitle = catalogEntry?.zhSubtitle.isNotEmpty == true
        ? catalogEntry!.zhSubtitle
        : (catalogEntry?.description.isNotEmpty == true
              ? catalogEntry!.description
              : '完成该插件的账号授权或安装后即可继续在对话中使用');

    void openDetailOrManager() {
      if (catalogEntry != null) {
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => PluginDetailPage(
              entry: catalogEntry,
              initialLocalPlugin: local,
              initialCliPlugin: cli,
            ),
          ),
        );
      } else {
        Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => const PluginsPage()),
        );
      }
    }

    return GlassSurface(
      key: ValueKey('inline-plugin-card-$cleanId'),
      tier: GlassTier.card,
      borderRadius: AppShape.radiusLg,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              PluginBrandIcon(
                pluginId: cleanId,
                displayName: displayName,
                iconUrl: catalogEntry?.iconUrl ?? '',
                localIconPath: resolveLocalPluginIconPath(dirPath),
                shelf: catalogEntry?.shelf,
                publisher:
                    catalogEntry?.publisher ?? MarketplacePublisher.community,
                size: 36,
                borderRadius: 10,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleSmall
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: (installed ? scheme.primary : dsh.warning)
                                .withValues(alpha: 0.13),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            installed ? '已安装 · 去授权' : '需安装插件',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: installed ? scheme.primary : dsh.warning,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              if (installed) ...[
                FilledButton.tonalIcon(
                  key: ValueKey('inline-plugin-card-auth-$cleanId'),
                  onPressed: () => unawaited(
                    showPluginCredentialsSheet(
                      context,
                      ref,
                      pluginId: cleanId,
                      displayName: displayName,
                      pluginDir: dirPath,
                      iconUrl: catalogEntry?.iconUrl ?? '',
                      localPlugin: local,
                      mobileCompat:
                          catalogEntry?.mobileCompat ?? PluginMobileCompat.oauth,
                    ),
                  ),
                  icon: const Icon(AppIcons.lock, size: 15),
                  label: const Text('去授权 / 管理凭据'),
                ),
                TextButton(
                  key: ValueKey('inline-plugin-card-detail-$cleanId'),
                  onPressed: openDetailOrManager,
                  child: const Text('查看详情'),
                ),
              ] else
                FilledButton.tonalIcon(
                  key: ValueKey('inline-plugin-card-install-$cleanId'),
                  onPressed: openDetailOrManager,
                  icon: const Icon(AppIcons.download, size: 15),
                  label: const Text('前往安装并授权'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _StreamingCardSkeleton extends StatelessWidget {
  const _StreamingCardSkeleton({required this.isIncomplete});
  final bool isIncomplete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    return GlassSurface(
      tier: GlassTier.card,
      borderRadius: AppShape.radiusLg,
      padding: const EdgeInsets.all(14),
      child: Row(
        children: [
          const SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator.adaptive(strokeWidth: 2),
          ),
          const SizedBox(width: 10),
          Text(
            isIncomplete ? '正在绘制可视化交互卡片…' : '卡片数据加载中…',
            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
          ),
        ],
      ),
    );
  }
}

/// Dispatches a parsed visual card spec to the appropriate interactive widget.
class VisualCardRenderer extends StatelessWidget {
  const VisualCardRenderer({
    super.key,
    required this.spec,
    this.onFillDraft,
  });

  final Map<String, Object?> spec;
  final ValueChanged<String>? onFillDraft;

  @override
  Widget build(BuildContext context) {
    final type = (spec['type'] as String? ?? '').trim().toLowerCase();
    return switch (type) {
      'chart' => VisualChartCard(spec: spec),
      'calculator' => _CalculatorCard(spec: spec),
      'checklist' => _ChecklistCard(spec: spec),
      'timer' => _TimerCard(spec: spec),
      'quiz' => _QuizCard(spec: spec),
      'form' => _FormCard(spec: spec, onFillDraft: onFillDraft),
      'html_app' => _HtmlMiniAppCard(spec: spec),
      _ => VisualChartCard(spec: spec),
    };
  }
}

class _CalculatorCard extends StatefulWidget {
  const _CalculatorCard({required this.spec});
  final Map<String, Object?> spec;

  @override
  State<_CalculatorCard> createState() => _CalculatorCardState();
}

class _CalculatorCardState extends State<_CalculatorCard> {
  final Map<String, double> _values = {};

  List<Map<String, Object?>> get _inputs {
    final raw = widget.spec['inputs'];
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map)
          {for (final e in item.entries) '${e.key}': e.value},
    ];
  }

  List<Map<String, Object?>> get _outputs {
    final raw = widget.spec['outputs'];
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map)
          {for (final e in item.entries) '${e.key}': e.value},
    ];
  }

  @override
  void initState() {
    super.initState();
    for (final inp in _inputs) {
      final id = (inp['id'] as String? ?? '').trim();
      if (id.isNotEmpty) {
        _values[id] = (inp['value'] as num? ?? inp['default'] as num?)
                ?.toDouble() ??
            (inp['min'] as num?)?.toDouble() ??
            0;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final scheme = theme.colorScheme;
    final title = (widget.spec['title'] as String? ?? '交互计算器').trim();

    return GlassSurface(
      tier: GlassTier.card,
      borderRadius: AppShape.radiusLg,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(AppIcons.generating, size: 16, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          for (final inp in _inputs) ...[
            Builder(
              builder: (context) {
                final id = (inp['id'] as String? ?? '').trim();
                final label = (inp['label'] as String? ?? id).trim();
                final minV = (inp['min'] as num?)?.toDouble() ?? 0;
                final maxV = (inp['max'] as num?)?.toDouble() ?? 100;
                final safeMax = maxV > minV ? maxV : minV + 1;
                final unit = (inp['unit'] as String? ?? '').trim();
                final cur = (_values[id] ?? minV).clamp(minV, safeMax);
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(label, style: theme.textTheme.bodySmall),
                        ),
                        Text(
                          '${cur.toStringAsFixed(cur == cur.roundToDouble() ? 0 : 2)}$unit',
                          style: AppType.monoSmall(
                            color: scheme.primary,
                          ).copyWith(fontWeight: FontWeight.w600),
                        ),
                      ],
                    ),
                    Slider(
                      value: cur,
                      min: minV,
                      max: safeMax,
                      onChanged: (v) => setState(() => _values[id] = v),
                    ),
                  ],
                );
              },
            ),
          ],
          if (_outputs.isNotEmpty) ...[
            Divider(color: scheme.outlineVariant.withValues(alpha: 0.4)),
            const SizedBox(height: 6),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                for (final out in _outputs)
                  Builder(
                    builder: (context) {
                      final label = (out['label'] as String? ?? '结果').trim();
                      final expr =
                          (out['expr'] as String? ??
                                  out['formula'] as String? ??
                                  '0')
                              .trim();
                      final unit = (out['unit'] as String? ?? '').trim();
                      final decimals = (out['decimals'] as num?)?.toInt() ?? 2;
                      final val = evaluateSafeFormula(expr, _values);
                      return Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.primary.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              label,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: dsh.textTertiary,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '${val.toStringAsFixed(decimals.clamp(0, 6))}$unit',
                              style: AppType.monoSmall(
                                color: scheme.primary,
                              ).copyWith(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _ChecklistCard extends StatefulWidget {
  const _ChecklistCard({required this.spec});
  final Map<String, Object?> spec;

  @override
  State<_ChecklistCard> createState() => _ChecklistCardState();
}

class _ChecklistCardState extends State<_ChecklistCard> {
  late final List<({String text, bool done})> _items;

  @override
  void initState() {
    super.initState();
    final raw = widget.spec['items'];
    _items = [
      if (raw is List)
        for (final x in raw)
          if (x is Map)
            (
              text: (x['text'] as String? ?? x['label'] as String? ?? '').trim(),
              done: x['done'] == true,
            )
          else
            (text: '$x', done: false),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final scheme = theme.colorScheme;
    final title = (widget.spec['title'] as String? ?? '任务清单').trim();
    final doneCount = _items.where((e) => e.done).length;
    final ratio = _items.isEmpty ? 0.0 : doneCount / _items.length;

    return GlassSurface(
      tier: GlassTier.card,
      borderRadius: AppShape.radiusLg,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(AppIcons.done, size: 16, color: dsh.success),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Text(
                '$doneCount / ${_items.length}',
                style: AppType.monoSmall(color: dsh.textTertiary),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(value: ratio, minHeight: 5),
          ),
          const SizedBox(height: 8),
          for (var i = 0; i < _items.length; i++)
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () => setState(() {
                _items[i] = (text: _items[i].text, done: !_items[i].done);
              }),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Row(
                  children: [
                    Icon(
                      _items[i].done ? AppIcons.checkboxOn : AppIcons.checkboxOff,
                      size: 18,
                      color: _items[i].done ? dsh.success : dsh.textTertiary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _items[i].text,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          decoration: _items[i].done
                              ? TextDecoration.lineThrough
                              : null,
                          color: _items[i].done
                              ? dsh.textTertiary
                              : scheme.onSurface,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _TimerCard extends ConsumerStatefulWidget {
  const _TimerCard({required this.spec});
  final Map<String, Object?> spec;

  @override
  ConsumerState<_TimerCard> createState() => _TimerCardState();
}

class _TimerCardState extends ConsumerState<_TimerCard> {
  late final int _totalSeconds;
  late int _remaining;
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    final sec = (widget.spec['seconds'] as num?)?.toInt();
    final min = (widget.spec['minutes'] as num?)?.toInt();
    _totalSeconds = (sec ?? ((min ?? 5) * 60)).clamp(1, 86400);
    _remaining = _totalSeconds;
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  void _toggle() {
    if (_ticker != null) {
      _ticker?.cancel();
      setState(() => _ticker = null);
      return;
    }
    if (_remaining <= 0) _remaining = _totalSeconds;
    final title = (widget.spec['title'] as String? ?? '计时器').trim();
    _ticker = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      if (_remaining <= 1) {
        t.cancel();
        setState(() {
          _remaining = 0;
          _ticker = null;
        });
        unawaited(
          ref.read(systemToolsProvider.notifier).notifyTurnEvent(
                title: '计时完成：$title',
                body: '你的倒计时已结束',
                urgent: true,
              ),
        );
        showBriefNotice(context, '计时完成：$title');
      } else {
        setState(() => _remaining--);
      }
    });
    setState(() {});
  }

  void _reset() {
    _ticker?.cancel();
    setState(() {
      _ticker = null;
      _remaining = _totalSeconds;
    });
  }

  String _format(int seconds) {
    final h = seconds ~/ 3600;
    final m = (seconds % 3600) ~/ 60;
    final s = seconds % 60;
    final mm = m.toString().padLeft(2, '0');
    final ss = s.toString().padLeft(2, '0');
    return h > 0 ? '${h.toString().padLeft(2, '0')}:$mm:$ss' : '$mm:$ss';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final title = (widget.spec['title'] as String? ?? '倒计时').trim();
    final progress = _totalSeconds == 0 ? 0.0 : _remaining / _totalSeconds;

    return GlassSurface(
      tier: GlassTier.card,
      borderRadius: AppShape.radiusLg,
      padding: const EdgeInsets.all(14),
      child: Row(
        children: [
          SizedBox(
            width: 52,
            height: 52,
            child: Stack(
              alignment: Alignment.center,
              children: [
                CircularProgressIndicator(value: progress, strokeWidth: 4),
                Icon(AppIcons.time, size: 18, color: scheme.primary),
              ],
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  _format(_remaining),
                  style: AppType.monoSmall(color: scheme.primary).copyWith(
                    fontSize: 22,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
          FilledButton.tonal(
            style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
            onPressed: _toggle,
            child: Text(_ticker != null ? '暂停' : '开始'),
          ),
          const SizedBox(width: 6),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: '重置',
            icon: const Icon(AppIcons.restart, size: 18),
            onPressed: _reset,
          ),
        ],
      ),
    );
  }
}

class _QuizCard extends StatefulWidget {
  const _QuizCard({required this.spec});
  final Map<String, Object?> spec;

  @override
  State<_QuizCard> createState() => _QuizCardState();
}

class _QuizCardState extends State<_QuizCard> {
  final Map<int, int> _picked = {};

  List<Map<String, Object?>> get _questions {
    final raw = widget.spec['questions'];
    if (raw is! List) return const [];
    return [
      for (final q in raw)
        if (q is Map) {for (final e in q.entries) '${e.key}': e.value},
    ];
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final scheme = theme.colorScheme;
    final title = (widget.spec['title'] as String? ?? '交互小测验').trim();
    final questions = _questions;
    var score = 0;
    for (var i = 0; i < questions.length; i++) {
      final ans = (questions[i]['answerIndex'] as num?)?.toInt();
      if (_picked[i] != null && _picked[i] == ans) score++;
    }

    return GlassSurface(
      tier: GlassTier.card,
      borderRadius: AppShape.radiusLg,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(AppIcons.generating, size: 16, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (_picked.isNotEmpty)
                Text(
                  '得分 $score / ${questions.length}',
                  style: AppType.monoSmall(color: dsh.success),
                ),
            ],
          ),
          const SizedBox(height: 10),
          for (var qi = 0; qi < questions.length; qi++) ...[
            if (qi > 0) const SizedBox(height: 12),
            Text(
              '${qi + 1}. ${(questions[qi]['prompt'] as String? ?? '').trim()}',
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Builder(
              builder: (context) {
                final opts = (questions[qi]['options'] as List?)
                        ?.map((e) => '$e')
                        .toList() ??
                    const <String>[];
                final ans = (questions[qi]['answerIndex'] as num?)?.toInt();
                final sel = _picked[qi];
                final expl = (questions[qi]['explanation'] as String? ?? '').trim();
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var oi = 0; oi < opts.length; oi++)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 5),
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            alignment: Alignment.centerLeft,
                            side: BorderSide(
                              color: sel == null
                                  ? scheme.outlineVariant
                                  : oi == ans
                                  ? dsh.success
                                  : oi == sel
                                  ? dsh.danger
                                  : scheme.outlineVariant,
                            ),
                            backgroundColor: sel == null
                                ? null
                                : oi == ans
                                ? dsh.success.withValues(alpha: 0.12)
                                : oi == sel
                                ? dsh.danger.withValues(alpha: 0.12)
                                : null,
                          ),
                          onPressed: () => setState(() => _picked[qi] = oi),
                          child: Text(opts[oi]),
                        ),
                      ),
                    if (sel != null && expl.isNotEmpty)
                      Text(
                        expl,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: dsh.textTertiary,
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
        ],
      ),
    );
  }
}

class _FormCard extends StatefulWidget {
  const _FormCard({required this.spec, this.onFillDraft});
  final Map<String, Object?> spec;
  final ValueChanged<String>? onFillDraft;

  @override
  State<_FormCard> createState() => _FormCardState();
}

class _FormCardState extends State<_FormCard> {
  final Map<String, TextEditingController> _textCtrls = {};
  final Map<String, String> _selectVals = {};
  final Map<String, bool> _boolVals = {};

  List<Map<String, Object?>> get _fields {
    final raw = widget.spec['fields'];
    if (raw is! List) return const [];
    return [
      for (final f in raw)
        if (f is Map) {for (final e in f.entries) '${e.key}': e.value},
    ];
  }

  @override
  void initState() {
    super.initState();
    for (final f in _fields) {
      final id = (f['id'] as String? ?? f['label'] as String? ?? '').trim();
      final kind = (f['type'] as String? ?? 'text').trim().toLowerCase();
      final def = f['defaultValue'] ?? f['default'] ?? f['value'];
      if (kind == 'toggle') {
        _boolVals[id] = def == true;
      } else if (kind == 'select') {
        final opts = (f['options'] as List?)?.map((e) => '$e').toList() ?? [];
        _selectVals[id] = def is String && def.isNotEmpty
            ? def
            : (opts.isNotEmpty ? opts.first : '');
      } else {
        _textCtrls[id] = TextEditingController(text: def?.toString() ?? '');
      }
    }
  }

  @override
  void dispose() {
    for (final c in _textCtrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _submit() {
    final buf = StringBuffer();
    final title = (widget.spec['title'] as String? ?? '表单回复').trim();
    buf.writeln('【$title】');
    for (final f in _fields) {
      final id = (f['id'] as String? ?? f['label'] as String? ?? '').trim();
      final label = (f['label'] as String? ?? id).trim();
      final kind = (f['type'] as String? ?? 'text').trim().toLowerCase();
      final val = switch (kind) {
        'toggle' => (_boolVals[id] ?? false) ? '是' : '否',
        'select' => _selectVals[id] ?? '',
        _ => _textCtrls[id]?.text.trim() ?? '',
      };
      buf.writeln('- $label：$val');
    }
    final formatted = buf.toString().trim();
    if (widget.onFillDraft != null) {
      widget.onFillDraft!(formatted);
      showBriefNotice(context, '已填入输入框，确认后即可发送');
    } else {
      Clipboard.setData(ClipboardData(text: formatted));
      showBriefNotice(context, '已复制表单结果');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final title = (widget.spec['title'] as String? ?? '交互表单').trim();
    final submitLabel = (widget.spec['submitLabel'] as String? ?? '填入对话').trim();

    return GlassSurface(
      tier: GlassTier.card,
      borderRadius: AppShape.radiusLg,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            title,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 10),
          for (final f in _fields) ...[
            Builder(
              builder: (context) {
                final id =
                    (f['id'] as String? ?? f['label'] as String? ?? '').trim();
                final label = (f['label'] as String? ?? id).trim();
                final kind =
                    (f['type'] as String? ?? 'text').trim().toLowerCase();
                if (kind == 'toggle') {
                  return SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: Text(label, style: theme.textTheme.bodyMedium),
                    value: _boolVals[id] ?? false,
                    onChanged: (v) => setState(() => _boolVals[id] = v),
                  );
                }
                if (kind == 'select') {
                  final opts =
                      (f['options'] as List?)?.map((e) => '$e').toList() ?? [];
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(label, style: theme.textTheme.bodySmall),
                        const SizedBox(height: 4),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final opt in opts)
                              ChoiceChip(
                                label: Text(opt),
                                selected: _selectVals[id] == opt,
                                onSelected: (_) =>
                                    setState(() => _selectVals[id] = opt),
                              ),
                          ],
                        ),
                      ],
                    ),
                  );
                }
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: TextField(
                    controller: _textCtrls[id],
                    keyboardType: kind == 'number'
                        ? const TextInputType.numberWithOptions(decimal: true)
                        : TextInputType.text,
                    decoration: InputDecoration(
                      labelText: label,
                      hintText: (f['placeholder'] as String?)?.trim(),
                      isDense: true,
                    ),
                  ),
                );
              },
            ),
          ],
          const SizedBox(height: 6),
          FilledButton.icon(
            onPressed: _submit,
            icon: const Icon(AppIcons.done, size: 16),
            label: Text(submitLabel),
          ),
        ],
      ),
    );
  }
}

class _HtmlMiniAppCard extends ConsumerWidget {
  const _HtmlMiniAppCard({required this.spec});
  final Map<String, Object?> spec;

  Future<File> _stageHtmlFile(String title, String html) async {
    final safe = title.replaceAll(RegExp(r'[^A-Za-z0-9_\-]'), '_');
    final file = File(
      '${Directory.systemTemp.path}/agy_miniapp_${safe.isEmpty ? "app" : safe}_${html.hashCode.abs()}.html',
    );
    await file.writeAsString(html);
    return file;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final scheme = theme.colorScheme;
    final title = (spec['title'] as String? ?? 'HTML 交互小应用').trim();
    final desc = (spec['description'] as String? ?? '点击可在浏览器独立运行或查看源码').trim();
    final html = (spec['html'] as String? ?? '').trim();

    return GlassSurface(
      tier: GlassTier.card,
      borderRadius: AppShape.radiusLg,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(AppIcons.webConsole, size: 18, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      desc,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: dsh.textTertiary,
                        fontSize: 11.5,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              FilledButton.tonalIcon(
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: html.isEmpty
                    ? null
                    : () async {
                        final f = await _stageHtmlFile(title, html);
                        await ref
                            .read(systemToolsProvider.notifier)
                            .openLocalFile(f.path, mimeType: 'text/html');
                      },
                icon: const Icon(AppIcons.openExternal, size: 15),
                label: const Text('在浏览器运行'),
              ),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: html.isEmpty
                    ? null
                    : () async {
                        final f = await _stageHtmlFile(title, html);
                        if (!context.mounted) return;
                        await Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => ChatFileViewerPage(
                              filePath: f.path,
                              title: '$title.html',
                            ),
                          ),
                        );
                      },
                icon: const Icon(AppIcons.code, size: 15),
                label: const Text('查看源码'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
