import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:odoo_delivery_app/NavBars/Pickings/PickingFormPage/services/hive_service.dart';

void main() {
  late Directory dir;
  final hive = HiveService();

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pending_updates_test');
    Hive.init(dir.path);
    await hive.initialize();
  });

  tearDown(() async {
    await Hive.deleteFromDisk();
    await Hive.close();
    await dir.delete(recursive: true);
  });

  test('records the cached write_date as the base of the first edit', () async {
    await hive.savePickings([
      {'id': 7, 'name': 'WH/OUT/7', 'write_date': '2026-12-01 10:00:00'},
    ]);

    await hive.savePendingUpdates(7, {
      'title': 'WH/OUT/7',
      'updates': {'origin': 'A'},
    });

    final queued = (await hive.getPendingUpdates()).single.pickingData;
    expect(queued[HiveService.baseWriteDateKey], '2026-12-01 10:00:00');
    expect(queued['updates'], {'origin': 'A'});
  });

  test('a second offline edit merges instead of replacing the first', () async {
    await hive.savePickings([
      {'id': 7, 'name': 'WH/OUT/7', 'write_date': '2026-12-01 10:00:00'},
    ]);
    await hive.savePendingUpdates(7, {
      'title': 'WH/OUT/7',
      'partner_name': 'Azure',
      'updates': {'origin': 'A', 'note': 'first'},
    });

    await hive.upsertPickings([
      {'id': 7, 'name': 'WH/OUT/7', 'write_date': '2026-12-02 09:00:00'},
    ]);
    await hive.savePendingUpdates(7, {
      'title': 'WH/OUT/7',
      'partner_name': null,
      'updates': {'note': 'second'},
    });

    final queued = (await hive.getPendingUpdates()).single.pickingData;
    expect(queued['updates'], {'origin': 'A', 'note': 'second'});
    expect(queued['partner_name'], 'Azure');
    expect(
      queued[HiveService.baseWriteDateKey],
      '2026-12-01 10:00:00',
      reason: 'the base is what the first edit was made against',
    );
  });

  test('a new edit clears a conflict flag', () async {
    await hive.replacePendingUpdates(7, {
      'updates': {'origin': 'A'},
      HiveService.conflictKey: true,
    });

    await hive.savePendingUpdates(7, {
      'updates': {'origin': 'B'},
    });

    final queued = (await hive.getPendingUpdates()).single.pickingData;
    expect(queued.containsKey(HiveService.conflictKey), isFalse);
    expect(queued['updates'], {'origin': 'B'});
  });

  test('upsertPickings keeps the rest of the cache', () async {
    await hive.savePickings([
      {'id': 1, 'name': 'A'},
      {'id': 2, 'name': 'B'},
    ]);
    await hive.upsertPickings([
      {'id': 2, 'name': 'B2'},
    ]);

    final names = (await hive.getPickings()).map((p) => p.name).toSet();
    expect(names, {'A', 'B2'});
  });
}
