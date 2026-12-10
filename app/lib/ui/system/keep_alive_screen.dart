// Adapted from DSH Go (AGPL-3.0) — see THIRD_PARTY_NOTICES.md.

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../state/phone_state.dart';
import '../../state/settings_state.dart';
import '../../state/system_state.dart';
import '../common/brief_notice.dart';
import '../common/overview_card.dart';
import '../common/settings_widgets.dart';
import '../common/status_dot.dart';
import '../phone/phone_control_screen.dart';
import '../shell/page_frame.dart';
import '../theme/theme.dart';

/// Chinese ROM background keep-alive assistant, Shizuku deep keep-alive, and GitHub APK updater.
class KeepAliveScreen extends ConsumerStatefulWidget {
  const KeepAliveScreen({super.key});

  @override
  ConsumerState<KeepAliveScreen> createState() => _KeepAliveScreenState();
}

class _KeepAliveScreenState extends ConsumerState<KeepAliveScreen> {
  bool _disablePhantomProcs = true;

  @override
  Widget build(BuildContext context) {
    final sys = ref.watch(systemToolsProvider);
    final keepScreenOn = ref.watch(
      settingsProvider.select((s) => s.keepScreenOnWhileRunning),
    );
    final phone = ref.watch(phoneControlProvider);
    final dev = sys.device;
    final dsh = DshColors.of(context);
    final theme = Theme.of(context);
    final privilegedReady = phone.privilegedReady;
    final privLabel = phone.rootAvailable
        ? 'Root 已就绪 (UID 0 · 免 Shizuku)'
        : !phone.shizukuInstalled
        ? '未检测到 Root 或 Shizuku'
        : !phone.shizukuRunning
        ? 'Shizuku 未启动'
        : !phone.shizukuPermissionGranted
        ? 'Shizuku 待授权'
        : 'Shizuku 已就绪 (uid ${phone.shizukuUid ?? 2000})';
    final keepAliveResult = sys.shizukuKeepAliveResult;

    return AppPage.list(
      title: '保活与更新',
      subtitle: const Text('Root / Shizuku 深度保活、自动恢复无障碍与省电豁免'),
      actions: [
        GlassIconButton(
          icon: AppIcons.refresh,
          tooltip: '刷新状态',
          onPressed: () {
            unawaited(ref.read(systemToolsProvider.notifier).refreshDeviceInfo());
            unawaited(ref.read(phoneControlProvider.notifier).refresh());
          },
        ),
      ],
      children: [
        OverviewCard(
          leading: OverviewGlyph(
            AppIcons.keepAlive,
            tint: dev.ignoringBatteryOptimizations ? 4 : 3,
          ),
          title: Text(
            dev.ignoringBatteryOptimizations ? '已忽略电池优化' : '当前受省电策略限制',
          ),
          subtitle: Text(
            '${dev.manufacturer} ${dev.model} · Android API ${dev.sdkInt}',
          ),
          footer: OverviewFooter(
            tone: dev.ignoringBatteryOptimizations
                ? StatusTone.ok
                : StatusTone.warn,
            text: dev.ignoringBatteryOptimizations
                ? '切后台时不易被系统回收'
                : '建议放行后台运行以避免任务中断',
          ),
        ),
        SettingsSection(
          title: 'Root / Shizuku 深度保活（推荐）',
          footer: const Text(
            '优先直接通过 Root（免 Shizuku）为 AGY Go 写入 Doze 白名单、解除 AppOps 后台限制、置为活跃待机桶、放行后台联网，并可选关闭 Android 12+ 幽灵进程限制。',
          ),
          children: [
            InfoRow(
              label: '特权引擎状态',
              value: privLabel,
            ),
            SettingsSwitchTile(
              icon: AppIcons.accessibility,
              tint: 4,
              title: 'Root 自动恢复无障碍服务',
              subtitle: '无障碍被系统杀后台或掉线时自动通过 Root 重新拉起并解除受限设置',
              value: phone.autoRestoreAccessibility,
              onChanged: (v) => unawaited(
                ref
                    .read(phoneControlProvider.notifier)
                    .setAutoRestoreAccessibility(v),
              ),
            ),
            SettingsTile(
              icon: AppIcons.verified,
              tint: 4,
              title: 'Root 一键静默授全套系统权限',
              subtitle: '自动授予所有文件访问、悬浮窗、电池白名单、受限设置与无障碍',
              onTap: () async {
                final res = await ref
                    .read(phoneControlProvider.notifier)
                    .grantAllPermissionsWithRoot();
                if (context.mounted) {
                  showBriefNotice(context, res.message);
                }
              },
            ),
            if (dev.sdkInt == 0 || dev.sdkInt >= 31)
              SettingsSwitchTile(
                icon: AppIcons.engine,
                tint: 2,
                title: '停用子进程限制（防幽灵进程杀手）',
                subtitle: '等价于开发者选项「停用子进程限制」，避免后台杀掉 agy 子进程',
                value: _disablePhantomProcs,
                onChanged: (v) => setState(() => _disablePhantomProcs = v),
              ),
            SettingsTile(
              icon: AppIcons.keepAlive,
              tint: privilegedReady ? 4 : 3,
              title: sys.applyingShizukuKeepAlive
                  ? '正在应用深度保活…'
                  : privilegedReady
                  ? (phone.rootAvailable ? '一键应用 Root 深度保活' : '一键应用 Shizuku 深度保活')
                  : '前往授权 Root / Shizuku',
              subtitle: privilegedReady
                  ? '对本应用执行 Doze + AppOps + 活跃桶 + 后台联网白名单'
                  : '在 KernelSU / Magisk 授予 Root 权限后即可免 Shizuku 使用',
              onTap: sys.applyingShizukuKeepAlive
                  ? null
                  : () async {
                      if (!privilegedReady) {
                        await Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const PhoneControlScreen(),
                          ),
                        );
                        return;
                      }
                      final res = await ref
                          .read(systemToolsProvider.notifier)
                          .applyShizukuKeepAlive(
                            disablePhantomProcKiller: _disablePhantomProcs,
                          );
                      if (!context.mounted) return;
                      if (res.ok) {
                        showBriefNotice(
                          context,
                          '${phone.rootAvailable ? "Root" : "Shizuku"} 深度保活已生效（${res.passedCount}/${res.totalCount} 项通过）',
                        );
                      } else {
                        showBriefNotice(
                          context,
                          res.error ?? '深度保活执行失败',
                        );
                      }
                    },
            ),
            if (keepAliveResult != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (keepAliveResult.error != null)
                      Text(
                        keepAliveResult.error!,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: dsh.danger,
                        ),
                      ),
                    for (final step in keepAliveResult.steps)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Row(
                          children: [
                            StatusDot(
                              tone: step.ok ? StatusTone.ok : StatusTone.warn,
                              size: 6,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                step.label,
                                style: theme.textTheme.bodySmall,
                              ),
                            ),
                            Text(
                              step.ok ? '已生效' : '跳过',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: step.ok ? dsh.success : dsh.textTertiary,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
        SettingsSection(
          title: '前台常亮与系统省电设置',
          footer: Text(_vendorHint(dev.manufacturer)),
          children: [
            SettingsSwitchTile(
              icon: AppIcons.tip,
              tint: 3,
              title: '模型运行时保持屏幕常亮',
              subtitle: '停留在 App 页面且模型思考/执行期间不自动熄屏，结束后自动恢复',
              value: keepScreenOn,
              onChanged: (v) => unawaited(
                ref
                    .read(settingsProvider.notifier)
                    .setKeepScreenOnWhileRunning(v),
              ),
            ),
            SettingsTile(
              icon: AppIcons.highPower,
              tint: 4,
              title: '申请无限制后台运行',
              subtitle: '向系统请求忽略 AGY Go 的电池优化',
              onTap: () => ref
                  .read(systemToolsProvider.notifier)
                  .requestIgnoreBatteryOptimization(),
            ),
            SettingsTile(
              icon: AppIcons.autostart,
              tint: 5,
              title: '打开厂商自启动与省电设置',
              subtitle: '适配 HyperOS / 鸿蒙 / ColorOS / OriginOS',
              onTap: () => ref
                  .read(systemToolsProvider.notifier)
                  .openVendorBackgroundSettings(),
            ),
          ],
        ),
        SettingsSection(
          title: '应用更新',
          footer: sys.updateError != null
              ? Text(sys.updateError!, style: TextStyle(color: dsh.danger))
              : sys.latestRelease != null &&
                    sys.latestRelease!.releaseNotes.isNotEmpty
              ? Text(sys.latestRelease!.releaseNotes)
              : null,
          children: [
            InfoRow(
              label: '当前版本',
              value: 'v${dev.versionName} (build ${dev.versionCode})',
              mono: true,
            ),
            if (sys.latestRelease != null)
              InfoRow(
                label: '最新版本',
                value: sys.latestRelease!.isNewer
                    ? '${sys.latestRelease!.tagName}（可更新）'
                    : '${sys.latestRelease!.tagName}（最新）',
              ),
            SettingsTile(
              icon: AppIcons.checkUpdate,
              tint: 0,
              title: sys.checkingUpdate ? '正在检查…' : '检查 GitHub 更新',
              onTap: sys.checkingUpdate
                  ? null
                  : () => ref
                        .read(systemToolsProvider.notifier)
                        .checkAppUpdate(),
            ),
            if (sys.latestRelease?.isNewer == true &&
                sys.latestRelease?.apkUrl != null)
              SettingsTile(
                icon: AppIcons.download,
                tint: 4,
                title: sys.installingUpdate ? '正在下载 APK…' : '下载并安装新版本',
                onTap: sys.installingUpdate
                    ? null
                    : () => ref
                          .read(systemToolsProvider.notifier)
                          .downloadAndInstallUpdate(),
              ),
          ],
        ),
      ],
    );
  }

  String _vendorHint(String manufacturer) {
    final m = manufacturer.toLowerCase();
    if (m.contains('xiaomi') || m.contains('redmi') || m.contains('poco')) {
      return '小米 / HyperOS 建议：先用上方「Shizuku 深度保活」，再在系统设置开启「自启动」、省电策略选「无限制」，并在多任务界面下拉加锁。若使用代理软件，请一并设为电池无限制以防切后台断流重试。';
    }
    if (m.contains('huawei') || m.contains('honor')) {
      return '华为 / 荣耀建议：在「应用启动管理」关闭自动管理，手动允许自启动、关联启动与后台活动；若已开启 Shizuku 可叠加使用上方深度保活。代理软件请一并设为手动管理。';
    }
    if (m.contains('oppo') || m.contains('oneplus') || m.contains('realme')) {
      return 'OPPO / 一加 / ColorOS 建议：叠加使用上方「Shizuku 深度保活」，并在系统设置允许「自启动」与「允许完全后台行为」，在多任务界面加锁。';
    }
    if (m.contains('vivo') || m.contains('iqoo')) {
      return 'vivo / iQOO 建议：叠加使用上方「Shizuku 深度保活」，并在「后台耗电管理」设为「允许后台高耗电」，开启应用自启动。';
    }
    return '建议使用上方「Shizuku 深度保活」并在系统电池设置中将 AGY Go（及代理软件）设为「不受限制」。模型运行与官方网页版隧道期间均会自动持有 CPU/Wi-Fi 唤醒锁。';
  }
}

typedef KeepAliveAndUpdateScreen = KeepAliveScreen;
