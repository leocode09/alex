import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// This build's name and version, read once per process. Null where the
/// platform has no package info (tests, some desktop builds).
final packageInfoProvider = FutureProvider<PackageInfo?>((ref) async {
  try {
    return await PackageInfo.fromPlatform();
  } catch (_) {
    return null;
  }
});

/// "Version 1.0.18 (19)", or "Version —" while unknown.
String versionLabel(PackageInfo? info) {
  if (info == null) return 'Version —';
  final build = info.buildNumber.trim();
  return build.isEmpty
      ? 'Version ${info.version}'
      : 'Version ${info.version} ($build)';
}
