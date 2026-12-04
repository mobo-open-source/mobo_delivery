import 'package:hive_ce/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../NavBars/Pickings/PickingFormPage/models/return_picking.dart';
import '../NavBars/Pickings/PickingFormPage/services/hive_service.dart';
import '../core/company/session/company_session_manager.dart';
import '../shared/utils/odoo_version.dart';
import 'offline_cache_status.dart';

/// Caches what the picking screens need to keep working offline.
///
/// Only the pickings a driver can still act on are kept: every picking that
/// is not done or cancelled, plus those done in the last [recentDoneDays]
/// days. Moves, partners, products and returns are then fetched for those
/// pickings only, so the cache stays bounded on a large database. Records are
/// read in batches of [_batchSize] so no single response grows unbounded.
///
/// Users and operation types are cached in full: both are small, and the
/// create-picking form offers all of them.
///
/// The outcome is recorded in [OfflineCacheStatus] for the Sync Center.
class PickingFormToOffline {
  /// How far back done pickings are kept, so recent deliveries can still be
  /// opened, returned or documented offline.
  static const int recentDoneDays = 30;

  static const int _batchSize = 200;

  final HiveService _hiveService = HiveService();

  /// Refreshes the offline cache. Never throws: a failure is recorded in
  /// [OfflineCacheStatus] and the previous cache is left as it was for any
  /// step that did not complete.
  Future<void> initializeOdooClient() async {
    try {
      final session = await CompanySessionManager.getCurrentSession();
      if (session == null) return;
      await _hiveService.initialize();

      final prefs = await SharedPreferences.getInstance();
      final version = prefs.getInt('version') ?? 0;

      final pickings = await _loadPickings(version);
      final pickingIds = pickings.map((p) => p['id'] as int).toList();

      final moves = await _loadMoves(pickingIds, version);
      final returns = await _loadReturns(pickings);

      final partnerIds = <int>{
        ...pickings.map((p) => _many2oneId(p['partner_id'])).whereType<int>(),
        ...returns.map((r) => _many2oneId(r['partner_id'])).whereType<int>(),
      };
      final productIds = moves
          .map((m) => _many2oneId(m['product_id']))
          .whereType<int>()
          .toSet();

      await _loadPartners(partnerIds);
      await _loadProducts(productIds);
      await _loadUsers();
      await _loadOperationTypes();

      await OfflineCacheStatus.recordSuccess();
    } catch (_) {
      await OfflineCacheStatus.recordFailure();
    }
  }

  /// Open pickings, plus those done within [recentDoneDays].
  Future<List<Map<String, dynamic>>> _loadPickings(int version) async {
    final cutoff = DateTime.now().toUtc().subtract(
      const Duration(days: recentDoneDays),
    );
    final domain = [
      '|',
      [
        'state',
        'not in',
        ['done', 'cancel'],
      ],
      '&',
      ['state', '=', 'done'],
      ['date_done', '>=', _odooDatetime(cutoff)],
    ];
    final pickings = await _searchReadAll('stock.picking', domain, [
      'id',
      'name',
      'note',
      'origin',
      'state',
      'scheduled_date',
      'date_deadline',
      'date_done',
      'is_locked',
      'move_type',
      'partner_id',
      'picking_type_id',
      'user_id',
      'company_id',
      'products_availability',
      'show_check_availability',
      'return_count',
      'return_ids',
      'write_date',
      if (version < 19) 'group_id',
    ]);
    await _hiveService.savePickings(pickings);
    return pickings;
  }

  Future<List<Map<String, dynamic>>> _loadMoves(
    List<int> pickingIds,
    int version,
  ) async {
    final moves = await _readByIds('stock.move', 'picking_id', pickingIds, [
      'id',
      'product_id',
      'product_uom_qty',
      stockMoveUomField(version),
      'picking_id',
      'state',
    ]);
    await _hiveService.saveStockMoves(moves);
    return moves;
  }

  /// Caches the returns of the cached pickings, one entry per return.
  Future<List<Map<String, dynamic>>> _loadReturns(
    List<Map<String, dynamic>> pickings,
  ) async {
    final originalByReturnId = <int, int>{};
    for (final picking in pickings) {
      final returnIds = picking['return_ids'];
      if (returnIds is! List) continue;
      for (final id in returnIds.whereType<int>()) {
        originalByReturnId[id] = picking['id'] as int;
      }
    }

    final returns = await _readByIds(
      'stock.picking',
      'id',
      originalByReturnId.keys.toList(),
      ['id', 'name', 'partner_id', 'scheduled_date', 'origin', 'state'],
    );

    final box = await Hive.openBox<ReturnPicking>('return_pickings');
    await box.clear();
    for (final data in returns) {
      final returnId = data['id'] as int;
      final pickingId = originalByReturnId[returnId] ?? 0;
      await box.put(
        '${pickingId}_$returnId',
        ReturnPicking(
          id: returnId,
          pickingId: pickingId,
          name: data['name'] is String ? data['name'] : '',
          partnerId: _many2oneId(data['partner_id']) ?? 0,
          scheduledDate: data['scheduled_date'] is String
              ? data['scheduled_date']
              : '',
          origin: data['origin'] is String ? data['origin'] : '',
          state: data['state'] is String ? data['state'] : '',
          data: data,
        ),
      );
    }
    return returns;
  }

  Future<void> _loadPartners(Set<int> ids) async {
    final partners = await _readByIds('res.partner', 'id', ids.toList(), [
      'id',
      'name',
      'street',
      'city',
      'zip',
      'state_id',
      'country_id',
    ]);
    await _hiveService.savePartners(partners);
  }

  Future<void> _loadProducts(Set<int> ids) async {
    final products = await _readByIds('product.product', 'id', ids.toList(), [
      'id',
      'name',
      'default_code',
      'list_price',
      'standard_price',
      'uom_id',
    ]);
    await _hiveService.saveProducts(products);
  }

  Future<void> _loadUsers() async {
    final users = await _searchReadAll(
      'res.users',
      [
        ['active', '=', true],
        ['share', '=', false],
      ],
      [
        'id',
        'name',
        'image_1920',
        'phone',
        'email',
        'company_id',
        'contact_address',
      ],
    );
    await _hiveService.saveUsers(users);
  }

  Future<void> _loadOperationTypes() async {
    final types = await _searchReadAll('stock.picking.type', [], [
      'id',
      'name',
      'default_location_src_id',
      'default_location_dest_id',
    ]);
    await _hiveService.saveOperationTypes(types);
  }

  /// Reads records whose [field] is in [ids], a batch of ids at a time.
  Future<List<Map<String, dynamic>>> _readByIds(
    String model,
    String field,
    List<int> ids,
    List<String> fields,
  ) async {
    final records = <Map<String, dynamic>>[];
    for (var start = 0; start < ids.length; start += _batchSize) {
      final chunk = ids.sublist(
        start,
        start + _batchSize > ids.length ? ids.length : start + _batchSize,
      );
      records.addAll(
        await _searchReadAll(model, [
          [field, 'in', chunk],
        ], fields),
      );
    }
    return records;
  }

  /// Runs `search_read` page by page until a short page comes back.
  Future<List<Map<String, dynamic>>> _searchReadAll(
    String model,
    List<dynamic> domain,
    List<String> fields,
  ) async {
    final records = <Map<String, dynamic>>[];
    var offset = 0;
    while (true) {
      final page = await CompanySessionManager.callKwWithCompany({
        'model': model,
        'method': 'search_read',
        'args': [domain],
        'kwargs': {
          'fields': fields,
          'limit': _batchSize,
          'offset': offset,
          'order': 'id',
        },
      });
      if (page is! List) {
        throw StateError('Unexpected $model search_read response');
      }
      records.addAll(page.map((e) => Map<String, dynamic>.from(e as Map)));
      if (page.length < _batchSize) return records;
      offset += _batchSize;
    }
  }

  static int? _many2oneId(dynamic value) =>
      value is List && value.isNotEmpty && value.first is int
      ? value.first as int
      : null;

  static String _odooDatetime(DateTime utc) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${utc.year}-${two(utc.month)}-${two(utc.day)} '
        '${two(utc.hour)}:${two(utc.minute)}:${two(utc.second)}';
  }
}
