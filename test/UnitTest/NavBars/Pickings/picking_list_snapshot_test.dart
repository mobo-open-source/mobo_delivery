import 'package:flutter_test/flutter_test.dart';
import 'package:odoo_delivery_app/NavBars/Pickings/PickingListPage/services/picking_service.dart';

/// Offline, a failed refresh keeps the previous pickings on screen. The page
/// clears the pagination before every fetch, so without putting it back the
/// count beside those pickings read "0/0".
void main() {
  PickingService loaded() {
    final s = PickingService();
    s.allPickingsByLocation = {
      'San Francisco': [
        {'id': 1, 'name': 'My Co/OUT/00001'},
        {'id': 2, 'name': 'My Co/OUT/00002'},
      ],
    };
    s.totalPickingsCount = {'San Francisco': 126};
    s.globalPickingCount = 126;
    s.currentPage = {'San Francisco': 0};
    s.hasNextPage = {'San Francisco': true};
    return s;
  }

  test('restoring after a failed refresh brings the count back', () {
    final s = loaded();
    final snap = s.snapshot();

    s.clearPaginationState(); // what the page does before every fetch
    expect(s.globalPickingCount, 0);
    expect(s.totalPickingsCount, isEmpty);

    s.restore(snap);
    expect(s.globalPickingCount, 126);
    expect(s.totalPickingsCount['San Francisco'], 126);
    expect(s.hasNextPage['San Francisco'], isTrue);
    expect(s.allPickingsByLocation['San Francisco'], hasLength(2));
  });

  test('the snapshot is a copy, not a view of the live state', () {
    final s = loaded();
    final snap = s.snapshot();

    s.allPickingsByLocation['San Francisco']!.clear();
    s.totalPickingsCount['San Francisco'] = 0;

    s.restore(snap);
    expect(s.allPickingsByLocation['San Francisco'], hasLength(2));
    expect(s.totalPickingsCount['San Francisco'], 126);
  });

  test('restoring twice from one snapshot gives the same result', () {
    final s = loaded();
    final snap = s.snapshot();
    s.restore(snap);
    s.allPickingsByLocation['San Francisco']!.clear();
    s.restore(snap);
    expect(s.allPickingsByLocation['San Francisco'], hasLength(2));
  });
}
