import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:odoo_delivery_app/LoginPage/services/storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('removes the pass key and history passwords, keeps the rest', () async {
    SharedPreferences.setMockInitialValues({
      'pass': 'secret',
      'url': 'https://example.com',
      'urlHistory': [
        jsonEncode({
          'protocol': 'https://',
          'url': 'example.com',
          'db': 'prod',
          'username': 'driver',
          'password': 'secret',
        }),
        'legacy-plain-entry',
      ],
    });

    await StorageService().purgeLegacyPlaintextPasswords();

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('pass'), isFalse);
    expect(prefs.getString('url'), 'https://example.com');

    final history = prefs.getStringList('urlHistory')!;
    expect(history, hasLength(2));
    final first = jsonDecode(history.first) as Map<String, dynamic>;
    expect(first.containsKey('password'), isFalse);
    expect(first['db'], 'prod');
    expect(first['username'], 'driver');
    expect(history.last, 'legacy-plain-entry');
  });

  test('does nothing when there is nothing to remove', () async {
    SharedPreferences.setMockInitialValues({});
    await StorageService().purgeLegacyPlaintextPasswords();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys(), isEmpty);
  });
}
