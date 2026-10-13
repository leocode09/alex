/// Pure decision logic for the `/devices/{installId}` report written by
/// `DeviceHeartbeatService`. Kept free of Firebase imports so it is unit
/// testable.
class DeviceReportGate {
  const DeviceReportGate._();

  /// A device with unchanged identity re-reports at most this often.
  static const Duration minInterval = Duration(hours: 12);

  /// Identity of what the admin sees for this install. Any change forces a
  /// report; an unchanged fingerprint only re-reports after [minInterval].
  static String fingerprint({
    required String uid,
    String? shopId,
    String? shopName,
    String? deviceName,
    String? appVersion,
  }) {
    return [uid, shopId, shopName, deviceName, appVersion]
        .map((v) => v ?? '')
        .join('\u001f');
  }

  static bool shouldReport({
    required String fingerprint,
    required String? lastFingerprint,
    required DateTime? lastReportedAt,
    required DateTime now,
  }) {
    if (lastFingerprint != fingerprint || lastReportedAt == null) {
      return true;
    }
    // A clock moved backwards makes the elapsed time meaningless.
    if (now.isBefore(lastReportedAt)) {
      return true;
    }
    return now.difference(lastReportedAt) >= minInterval;
  }
}
