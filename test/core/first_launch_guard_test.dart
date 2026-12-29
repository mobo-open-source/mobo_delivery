import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odoo_delivery_app/core/security/first_launch_guard.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory supportDir;
  const storage = FlutterSecureStorage();

  setUp(() async {
    supportDir = await Directory.systemTemp.createTemp('first_launch_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => supportDir.path,
        );
    FlutterSecureStorage.setMockInitialValues({
      'odoo_pass_https://old.example_db_user': 'old-secret',
      'mapToken': 'old-token',
    });
  });

  tearDown(() async {
    await supportDir.delete(recursive: true);
  });

  File marker() => File('${supportDir.path}/.install_marker');

  test('a fresh install clears what the Keychain kept', () async {
    SharedPreferences.setMockInitialValues({});

    await clearStaleSecureStorageOnFreshInstall();

    expect(await storage.readAll(), isEmpty);
    expect(marker().existsSync(), isTrue);
  });

  test('an update from a version without the marker keeps the session',
      () async {
    SharedPreferences.setMockInitialValues({'isLoggedIn': true});

    await clearStaleSecureStorageOnFreshInstall();

    expect(await storage.read(key: 'mapToken'), 'old-token');
    expect(marker().existsSync(), isTrue);
  });

  test('a relaunch after logout keeps the saved passwords', () async {
    marker().createSync();
    SharedPreferences.setMockInitialValues({});

    await clearStaleSecureStorageOnFreshInstall();

    expect(
      await storage.read(key: 'odoo_pass_https://old.example_db_user'),
      'old-secret',
    );
  });
}
