import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'secure_storage_service.dart';

/// Clears secure storage left behind by a previous install of the app.
///
/// iOS keeps Keychain entries after an app is uninstalled, so a reinstall
/// would otherwise find the previous user's saved passwords and map token.
/// SharedPreferences and the app's files are removed on uninstall, and
/// Android backup is disabled in the manifest so they are not restored.
///
/// A fresh install is detected by a marker file in the app support
/// directory. A file is used rather than a preference because logout clears
/// SharedPreferences, which would make the next launch look like a new
/// install and wipe the saved passwords of other accounts.
///
/// An update from a version without the marker still has its preferences,
/// so secure storage is only cleared when the preferences are empty too.
Future<void> clearStaleSecureStorageOnFreshInstall() async {
  try {
    final marker = File(
      '${(await getApplicationSupportDirectory()).path}/.install_marker',
    );
    if (await marker.exists()) return;

    final prefs = await SharedPreferences.getInstance();
    if (prefs.getKeys().isEmpty) {
      await SecureStorageService().deleteAllPasswords();
    }
    await marker.create(recursive: true);
  } catch (_) {
    // A failed check must not block the app from starting.
  }
}
