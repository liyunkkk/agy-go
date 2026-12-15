import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class PickedMediaItem {
  const PickedMediaItem({
    required this.name,
    required this.path,
    required this.mimeType,
    this.sizeBytes = 0,
    this.bytes,
  });

  factory PickedMediaItem.fromMap(Map<Object?, Object?> raw) => PickedMediaItem(
    name: raw['name'] as String? ?? 'attachment',
    path: raw['path'] as String? ?? '',
    mimeType: raw['mimeType'] as String? ?? 'application/octet-stream',
    sizeBytes: (raw['sizeBytes'] as num?)?.toInt() ?? 0,
    bytes: raw['bytes'] is Uint8List ? raw['bytes'] as Uint8List : null,
  );

  final String name;
  final String path;
  final String mimeType;
  final int sizeBytes;
  final Uint8List? bytes;

  bool get isImage => mimeType.toLowerCase().startsWith('image/');
}

class DeviceSystemInfo {
  const DeviceSystemInfo({
    this.manufacturer = 'Android',
    this.brand = '',
    this.model = '',
    this.sdkInt = 0,
    this.ignoringBatteryOptimizations = false,
    this.versionName = '2.0.0',
    this.versionCode = 3,
    this.foregroundServiceActive = false,
    this.wakeLockHeld = false,
    this.wifiLockHeld = false,
    this.silentAudioActive = false,
    this.lastForegroundError,
  });

  factory DeviceSystemInfo.fromMap(Map<Object?, Object?> raw) =>
      DeviceSystemInfo(
        manufacturer: raw['manufacturer'] as String? ?? 'Android',
        brand: raw['brand'] as String? ?? '',
        model: raw['model'] as String? ?? '',
        sdkInt: (raw['sdkInt'] as num?)?.toInt() ?? 0,
        ignoringBatteryOptimizations:
            raw['ignoringBatteryOptimizations'] == true,
        versionName: raw['versionName'] as String? ?? '2.0.0',
        versionCode: (raw['versionCode'] as num?)?.toInt() ?? 3,
        foregroundServiceActive: raw['foregroundServiceActive'] == true,
        wakeLockHeld: raw['wakeLockHeld'] == true,
        wifiLockHeld: raw['wifiLockHeld'] == true,
        silentAudioActive: raw['silentAudioActive'] == true,
        lastForegroundError: raw['lastForegroundError'] as String?,
      );

  final String manufacturer;
  final String brand;
  final String model;
  final int sdkInt;
  final bool ignoringBatteryOptimizations;
  final String versionName;
  final int versionCode;
  final bool foregroundServiceActive;
  final bool wakeLockHeld;
  final bool wifiLockHeld;
  final bool silentAudioActive;
  final String? lastForegroundError;
}

class AppReleaseInfo {
  const AppReleaseInfo({
    required this.tagName,
    required this.releaseNotes,
    this.apkUrl,
    this.apkSha256,
    this.htmlUrl,
    required this.isNewer,
  });

  final String tagName;
  final String releaseNotes;
  final String? apkUrl;
  final String? apkSha256;
  final String? htmlUrl;
  final bool isNewer;
}

class ShizukuKeepAliveStep {
  const ShizukuKeepAliveStep({
    required this.id,
    required this.label,
    required this.ok,
    this.detail = '',
  });

  factory ShizukuKeepAliveStep.fromMap(Map<Object?, Object?> raw) =>
      ShizukuKeepAliveStep(
        id: raw['id'] as String? ?? '',
        label: raw['label'] as String? ?? '',
        ok: raw['ok'] == true,
        detail: raw['detail'] as String? ?? '',
      );

  final String id;
  final String label;
  final bool ok;
  final String detail;
}

class ShizukuKeepAliveResult {
  const ShizukuKeepAliveResult({
    required this.ok,
    this.passedCount = 0,
    this.totalCount = 0,
    this.error,
    this.steps = const [],
    this.appliedAt,
  });

  factory ShizukuKeepAliveResult.fromMap(Map<Object?, Object?> raw) {
    final rawSteps = raw['steps'];
    final steps = rawSteps is List
        ? rawSteps
              .whereType<Map<Object?, Object?>>()
              .map(ShizukuKeepAliveStep.fromMap)
              .toList()
        : const <ShizukuKeepAliveStep>[];
    return ShizukuKeepAliveResult(
      ok: raw['ok'] == true,
      passedCount: (raw['passedCount'] as num?)?.toInt() ?? 0,
      totalCount: (raw['totalCount'] as num?)?.toInt() ?? steps.length,
      error: raw['error'] as String?,
      steps: steps,
      appliedAt: DateTime.now(),
    );
  }

  final bool ok;
  final int passedCount;
  final int totalCount;
  final String? error;
  final List<ShizukuKeepAliveStep> steps;
  final DateTime? appliedAt;
}

class SystemToolsState {
  const SystemToolsState({
    this.device = const DeviceSystemInfo(),
    this.checkingUpdate = false,
    this.installingUpdate = false,
    this.applyingShizukuKeepAlive = false,
    this.shizukuKeepAliveResult,
    this.latestRelease,
    this.updateError,
  });

  final DeviceSystemInfo device;
  final bool checkingUpdate;
  final bool installingUpdate;
  final bool applyingShizukuKeepAlive;
  final ShizukuKeepAliveResult? shizukuKeepAliveResult;
  final AppReleaseInfo? latestRelease;
  final String? updateError;

  SystemToolsState copyWith({
    DeviceSystemInfo? device,
    bool? checkingUpdate,
    bool? installingUpdate,
    bool? applyingShizukuKeepAlive,
    ShizukuKeepAliveResult? shizukuKeepAliveResult,
    AppReleaseInfo? latestRelease,
    String? updateError,
    bool clearError = false,
  }) => SystemToolsState(
    device: device ?? this.device,
    checkingUpdate: checkingUpdate ?? this.checkingUpdate,
    installingUpdate: installingUpdate ?? this.installingUpdate,
    applyingShizukuKeepAlive:
        applyingShizukuKeepAlive ?? this.applyingShizukuKeepAlive,
    shizukuKeepAliveResult:
        shizukuKeepAliveResult ?? this.shizukuKeepAliveResult,
    latestRelease: latestRelease ?? this.latestRelease,
    updateError: clearError ? null : (updateError ?? this.updateError),
  );
}

class SystemToolsController extends Notifier<SystemToolsState> {
  static const _channel = MethodChannel('agy/system');
  static const _latestReleaseApi =
      'https://api.github.com/repos/liyunkkk/agy-go/releases/latest';

  @override
  SystemToolsState build() {
    unawaited(refreshDeviceInfo());
    return const SystemToolsState();
  }

  Future<void> refreshDeviceInfo() async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'getDeviceInfo',
      );
      if (raw != null && ref.mounted) {
        state = state.copyWith(device: DeviceSystemInfo.fromMap(raw));
      }
    } on MissingPluginException {
      // Non-Android environment.
    }
  }

  Future<void> requestIgnoreBatteryOptimization() async {
    try {
      await _channel.invokeMethod<bool>('requestIgnoreBatteryOptimization');
      await Future<void>.delayed(const Duration(milliseconds: 600));
      await refreshDeviceInfo();
    } on MissingPluginException {
      // Non-Android environment.
    }
  }

  Future<void> openVendorBackgroundSettings() async {
    try {
      await _channel.invokeMethod<bool>('openVendorBackgroundSettings');
    } on MissingPluginException {
      // Non-Android environment.
    }
  }

  Future<ShizukuKeepAliveResult> applyShizukuKeepAlive({
    bool disablePhantomProcKiller = true,
  }) async {
    if (state.applyingShizukuKeepAlive) {
      return state.shizukuKeepAliveResult ??
          const ShizukuKeepAliveResult(ok: false, error: '正在执行 Shizuku 保活…');
    }
    state = state.copyWith(applyingShizukuKeepAlive: true);
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'applyShizukuKeepAlive',
        {'disablePhantomProcKiller': disablePhantomProcKiller},
      );
      final parsed = raw != null
          ? ShizukuKeepAliveResult.fromMap(raw)
          : const ShizukuKeepAliveResult(ok: false, error: '未收到 Shizuku 返回结果');
      if (ref.mounted) {
        state = state.copyWith(
          applyingShizukuKeepAlive: false,
          shizukuKeepAliveResult: parsed,
        );
      }
      await refreshDeviceInfo();
      return parsed;
    } on MissingPluginException {
      const res = ShizukuKeepAliveResult(
        ok: false,
        error: '仅支持在 Android 设备上执行 Shizuku 保活',
      );
      if (ref.mounted) {
        state = state.copyWith(
          applyingShizukuKeepAlive: false,
          shizukuKeepAliveResult: res,
        );
      }
      return res;
    } catch (e) {
      final res = ShizukuKeepAliveResult(ok: false, error: '$e');
      if (ref.mounted) {
        state = state.copyWith(
          applyingShizukuKeepAlive: false,
          shizukuKeepAliveResult: res,
        );
      }
      return res;
    }
  }

  Future<void> shareBytes({
    required Uint8List bytes,
    required String filename,
    required String mimeType,
    String title = '分享',
  }) async {
    await _channel.invokeMethod<String>('shareBytes', {
      'bytes': bytes,
      'filename': filename,
      'mimeType': mimeType,
      'title': title,
    });
  }

  Future<void> openLocalFile(
    String path, {
    String? mimeType,
    bool chooser = false,
  }) async {
    await _channel.invokeMethod<bool>('openLocalFile', {
      'path': path,
      if (mimeType != null && mimeType.isNotEmpty) 'mimeType': mimeType,
      if (chooser) 'chooser': true,
    });
  }

  Future<void> shareLocalFile(
    String path, {
    String? title,
    String? mimeType,
  }) async {
    await _channel.invokeMethod<bool>('shareLocalFile', {
      'path': path,
      if (title != null && title.isNotEmpty) 'title': title,
      if (mimeType != null && mimeType.isNotEmpty) 'mimeType': mimeType,
    });
  }

  Future<String?> saveFileToDownloads(
    String path, {
    String? filename,
  }) async {
    return _channel.invokeMethod<String>('saveFileToDownloads', {
      'path': path,
      if (filename != null && filename.isNotEmpty) 'filename': filename,
    });
  }

  Future<String?> shareLocalFile(
    String path, {
    String? mimeType,
    String title = '分享文件',
  }) async {
    return _channel.invokeMethod<String>('shareLocalFile', {
      'path': path,
      if (mimeType != null && mimeType.isNotEmpty) 'mimeType': mimeType,
      'title': title,
    });
  }

  Future<String?> saveFileToDownloads(String path, {String? filename}) async {
    return _channel.invokeMethod<String>('saveFileToDownloads', {
      'path': path,
      if (filename != null && filename.isNotEmpty) 'filename': filename,
    });
  }

  Future<String?> installLocalApk(String path) async {
    return _channel.invokeMethod<String>('installLocalApk', {
      'path': path,
    });
  }

  Future<PickedMediaItem?> pickImage() => _invokePicker('pickImage');

  Future<List<PickedMediaItem>> pickImages({int maxCount = 9}) async {
    final limit = maxCount.clamp(1, 20);
    try {
      final raw = await _channel.invokeMethod<List<Object?>>(
        'pickImages',
        {'maxCount': limit},
      );
      if (raw == null || raw.isEmpty) return const [];
      return [
        for (final entry in raw)
          if (entry is Map<Object?, Object?>) PickedMediaItem.fromMap(entry),
      ];
    } on MissingPluginException {
      return const [];
    } on PlatformException {
      return const [];
    }
  }

  Future<PickedMediaItem?> capturePhoto() => _invokePicker('capturePhoto');

  Future<PickedMediaItem?> pickFile() => _invokePicker('pickFile');

  Future<PickedMediaItem?> _invokePicker(String method) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(method);
      if (raw == null) return null;
      return PickedMediaItem.fromMap(raw);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<void> notifyTurnEvent({
    required String title,
    required String body,
    bool urgent = false,
  }) async {
    try {
      await _channel.invokeMethod<bool>('notifyTurnEvent', {
        'title': title,
        'body': body,
        'urgent': urgent,
      });
    } on MissingPluginException {
      // Non-Android environment.
    }
  }

  Future<void> checkAppUpdate() async {
    state = state.copyWith(checkingUpdate: true, clearError: true);
    if (state.device.sdkInt == 0) {
      await refreshDeviceInfo();
      if (!ref.mounted) return;
    }
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client.getUrl(Uri.parse(_latestReleaseApi));
      req.headers.set('Accept', 'application/vnd.github+json');
      req.headers.set('User-Agent', 'agy-go/${state.device.versionName}');
      final resp = await req.close().timeout(const Duration(seconds: 20));
      final body = await resp.transform(utf8.decoder).join();
      if (resp.statusCode == 404) {
        if (!ref.mounted) return;
        state = state.copyWith(
          checkingUpdate: false,
          latestRelease: AppReleaseInfo(
            tagName: 'v${state.device.versionName}',
            releaseNotes: '当前仓库尚未发布 GitHub Release，你正在使用最新开发版。',
            isNewer: false,
          ),
        );
        return;
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw HttpException('GitHub API 返回 HTTP ${resp.statusCode}');
      }
      final json = jsonDecode(body) as Map<String, dynamic>;
      final tag = (json['tag_name'] as String? ?? '').trim();
      final notes = (json['body'] as String? ?? '').trim();
      final htmlUrl = json['html_url'] as String?;
      final selected = selectReleaseApkAsset(json['assets'], notes);
      final newer = isVersionNewer(tag, state.device.versionName);
      if (!ref.mounted) return;
      state = state.copyWith(
        checkingUpdate: false,
        latestRelease: AppReleaseInfo(
          tagName: tag,
          releaseNotes: notes,
          apkUrl: selected.apkUrl,
          apkSha256: selected.apkSha256,
          htmlUrl: htmlUrl,
          isNewer: newer,
        ),
      );
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(checkingUpdate: false, updateError: e.toString());
    } finally {
      client.close(force: true);
    }
  }

  Future<void> downloadAndInstallUpdate() async {
    final release = state.latestRelease;
    final apkUrl = release?.apkUrl;
    if (apkUrl == null || apkUrl.isEmpty) return;
    state = state.copyWith(installingUpdate: true, clearError: true);
    try {
      await _channel.invokeMethod<String>('downloadAndInstallApk', {
        'url': apkUrl,
        if (release?.apkSha256 != null) 'sha256': release!.apkSha256,
      });
      if (!ref.mounted) return;
      state = state.copyWith(installingUpdate: false);
    } on PlatformException catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(
        installingUpdate: false,
        updateError: (e.message != null && e.message!.trim().isNotEmpty)
            ? e.message!.trim()
            : e.toString(),
      );
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(
        installingUpdate: false,
        updateError: e.toString(),
      );
    }
  }

  Future<String> getLauncherIcon() async {
    try {
      return await _channel.invokeMethod<String>('getLauncherIcon') ??
          'default';
    } on MissingPluginException {
      return 'default';
    } catch (_) {
      return 'default';
    }
  }

  Future<bool> setLauncherIcon(String id) async {
    try {
      return await _channel.invokeMethod<bool>('setLauncherIcon', {'id': id}) ??
          false;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Deterministically picks the best APK asset from a GitHub Release payload,
  /// preferring the standard `arm64` APK over bundled-PRoot or generic builds,
  /// and keeping the SHA-256 digest strictly paired with the selected asset.
  static ({String? apkUrl, String? apkSha256}) selectReleaseApkAsset(
    Object? rawAssets,
    String releaseNotes,
  ) {
    String? apkUrl;
    String? apkSha256;
    var bestRank = -1;
    if (rawAssets is List) {
      for (final a in rawAssets.whereType<Map>()) {
        final name = (a['name'] as String? ?? '').toLowerCase();
        if (!name.endsWith('.apk')) continue;
        final url = a['browser_download_url'] as String?;
        if (url == null || url.isEmpty) continue;
        final rank = name.contains('arm64')
            ? (name.contains('proot') ? 2 : 3)
            : 1;
        if (rank > bestRank) {
          bestRank = rank;
          apkUrl = url;
          apkSha256 = null;
          final rawDigest = (a['digest'] as String? ?? '').trim().toLowerCase();
          if (rawDigest.startsWith('sha256:')) {
            final hex = rawDigest.substring('sha256:'.length).trim();
            if (RegExp(r'^[0-9a-f]{64}$').hasMatch(hex)) {
              apkSha256 = hex;
            }
          }
        }
      }
    }
    apkSha256 ??= RegExp(
      r'sha-?256[:\s`]+([0-9a-fA-F]{64})',
      caseSensitive: false,
    ).firstMatch(releaseNotes)?.group(1)?.toLowerCase();
    return (apkUrl: apkUrl, apkSha256: apkSha256);
  }

  static bool isVersionNewer(String remoteTag, String localVersion) {
    List<int> parseParts(String v) => v
        .replaceFirst(RegExp(r'^[vV]'), '')
        .split('+')
        .first
        .split('-')
        .first
        .split('.')
        .map((s) => int.tryParse(s) ?? 0)
        .toList();

    final r = parseParts(remoteTag);
    final l = parseParts(localVersion);
    final len = r.length > l.length ? r.length : l.length;
    for (var i = 0; i < len; i++) {
      final rv = i < r.length ? r[i] : 0;
      final lv = i < l.length ? l[i] : 0;
      if (rv > lv) return true;
      if (rv < lv) return false;
    }
    return false;
  }
}

final systemToolsProvider =
    NotifierProvider<SystemToolsController, SystemToolsState>(
      SystemToolsController.new,
    );
