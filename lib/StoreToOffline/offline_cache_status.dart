import 'package:shared_preferences/shared_preferences.dart';

/// Outcome of the last offline cache refresh, shown in the Sync Center.
class OfflineCacheStatus {
  /// When the cache was last refreshed completely, or null if never.
  final DateTime? lastSuccess;

  /// When the last refresh failed, or null if the latest one succeeded.
  final DateTime? lastFailure;

  const OfflineCacheStatus({this.lastSuccess, this.lastFailure});

  static const _successKey = 'offlineCacheLastSuccess';
  static const _failureKey = 'offlineCacheLastFailure';

  /// True when the most recent refresh attempt failed.
  bool get lastRefreshFailed => lastFailure != null;

  static Future<OfflineCacheStatus> read() async {
    final prefs = await SharedPreferences.getInstance();
    DateTime? parse(String key) {
      final value = prefs.getString(key);
      return value == null ? null : DateTime.tryParse(value);
    }

    return OfflineCacheStatus(
      lastSuccess: parse(_successKey),
      lastFailure: parse(_failureKey),
    );
  }

  static Future<void> recordSuccess() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_successKey, DateTime.now().toIso8601String());
    await prefs.remove(_failureKey);
  }

  static Future<void> recordFailure() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_failureKey, DateTime.now().toIso8601String());
  }
}
