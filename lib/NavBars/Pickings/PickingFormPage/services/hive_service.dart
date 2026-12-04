import 'package:hive_ce/hive.dart';
import '../../../AttachDocument/models/pending_attachment.dart';
import '../../CreateNewPicking/models/Hive/pending_creates.dart';
import '../models/operation_type.dart';
import '../models/partner.dart';
import '../models/partner_details.dart';
import '../models/pending_updates.dart';
import '../models/pending_validation.dart';
import '../models/picking_form.dart';
import '../models/product.dart';
import '../models/product_update.dart';
import '../models/stock_move.dart';
import '../models/user.dart';

/// Central service for all Hive storage operations in the app.
///
/// Manages multiple typed boxes for:
/// • Cached Odoo master data (products, partners, users, operation types)
/// • Stock pickings & return pickings
/// • Stock moves
/// • Offline pending actions (validations, cancellations, updates, new creations, product line updates)
/// • Partner details (address + image)
///
/// Master-data saves clear and rewrite their box. Pickings can also be added
/// or refreshed one at a time with [upsertPickings], which keeps the rest of
/// the offline cache. Pending queues are never cleared by a save.
class HiveService {
  static const String _pickingBoxName = 'stock_picking_box';
  static const String _pickingReturnBoxName = 'stock_picking_return_box';
  static const String _productBoxName = 'product_product_box';
  static const String _partnerBoxName = 'res_partner_box';
  static const String _userBoxName = 'res_users_box';
  static const String _moveBoxName = 'stock_move_box';
  static const String _pendingValidationsBox = 'pending_validations';
  static const String _pendingCancellationsBox = 'pending_cancellations';
  static const String _pendingUpdatesBox = 'pending_updates';
  static const String _pendingCreatesBox = 'pending_creates';
  static const String _productUpdatesBox = 'product_updates';
  static const String _pendingAttachmentsBox = 'pending_attachments';
  static const String _operationTypeBoxName = 'operation_type_box';
  static const String _partnerDetailsBoxName = 'partner_details_box';
  static const String _pickingWriteDatesBox = 'picking_write_dates';

  /// Key in a queued header update holding the picking's server
  /// `write_date` at the time of the first offline edit, so the sync can tell
  /// whether someone else changed the picking meanwhile.
  static const String baseWriteDateKey = 'base_write_date';

  /// Key set on a queued header update the sync held back because the
  /// picking changed on the server after the offline edit.
  static const String conflictKey = 'conflict';
  late Box<int> _totalCountBox;

  static void Function()? onPendingQueueChanged;

  Future<void> initialize() async {
    if (!Hive.isAdapterRegistered(1))
      Hive.registerAdapter(PickingFormAdapter());
    if (!Hive.isAdapterRegistered(2)) Hive.registerAdapter(ProductAdapter());
    if (!Hive.isAdapterRegistered(3)) Hive.registerAdapter(PartnerAdapter());
    if (!Hive.isAdapterRegistered(4)) Hive.registerAdapter(UserAdapter());
    if (!Hive.isAdapterRegistered(5)) Hive.registerAdapter(StockMoveAdapter());
    if (!Hive.isAdapterRegistered(6))
      Hive.registerAdapter(PendingValidationAdapter());
    if (!Hive.isAdapterRegistered(7))
      Hive.registerAdapter(PendingUpdatesAdapter());
    if (!Hive.isAdapterRegistered(8))
      Hive.registerAdapter(PendingCreatesAdapter());
    if (!Hive.isAdapterRegistered(9))
      Hive.registerAdapter(ProductUpdatesAdapter());
    if (!Hive.isAdapterRegistered(10))
      Hive.registerAdapter(OperationTypeAdapter());
    if (!Hive.isAdapterRegistered(12))
      Hive.registerAdapter(PartnerDetailsAdapter());
    if (!Hive.isAdapterRegistered(11))
      Hive.registerAdapter(PendingAttachmentAdapter());

    await Hive.openBox<PickingForm>(_pickingBoxName);
    await Hive.openBox<PickingForm>(_pickingReturnBoxName);
    await Hive.openBox<Product>(_productBoxName);
    await Hive.openBox<Partner>(_partnerBoxName);
    await Hive.openBox<User>(_userBoxName);
    await Hive.openBox<StockMove>(_moveBoxName);
    await Hive.openBox<PendingValidation>(_pendingValidationsBox);
    await Hive.openBox<PendingValidation>(_pendingCancellationsBox);
    await Hive.openBox<PendingUpdates>(_pendingUpdatesBox);
    await Hive.openBox<PendingCreates>(_pendingCreatesBox);
    await Hive.openBox<ProductUpdates>(_productUpdatesBox);
    await Hive.openBox<PendingAttachment>(_pendingAttachmentsBox);
    await Hive.openBox<OperationType>(_operationTypeBoxName);
    await Hive.openBox<PartnerDetails>(_partnerDetailsBoxName);
    await Hive.openBox<String>(_pickingWriteDatesBox);

    _totalCountBox = await Hive.openBox<int>('totalCountBox');
  }

  Future<void> saveTotalCount(int count) async {
    await _totalCountBox.put('total', count);
  }

  int getTotalCount() => _totalCountBox.get('total') ?? 0;

  /// Queues a picking validation to be executed when online
  Future<void> savePendingValidation(
    int pickingId,
    Map<String, dynamic> pickingData,
  ) async {
    final box = Hive.box<PendingValidation>(_pendingValidationsBox);
    final pendingValidation = PendingValidation(
      pickingId: pickingId,
      pickingData: pickingData,
    );
    await box.put('pending_$pickingId', pendingValidation);
    onPendingQueueChanged?.call();
  }

  Future<List<PendingValidation>> getPendingValidations() async {
    if (!Hive.isBoxOpen(_pendingValidationsBox)) {
      await Hive.openBox<PendingValidation>(_pendingValidationsBox);
    }
    final box = Hive.box<PendingValidation>(_pendingValidationsBox);
    return box.values.toList();
  }

  Future<void> clearPendingValidation(int pickingId) async {
    final box = Hive.box<PendingValidation>(_pendingValidationsBox);
    await box.delete('pending_$pickingId');
  }

  Future<void> clearAllPendingValidations() async {
    final box = Hive.box<PendingValidation>(_pendingValidationsBox);
    await box.clear();
  }

  Future<void> savePendingCancellation(
    int pickingId,
    Map<String, dynamic> pickingData,
  ) async {
    final box = Hive.box<PendingValidation>(_pendingCancellationsBox);
    final pendingCancellation = PendingValidation(
      pickingId: pickingId,
      pickingData: pickingData,
    );
    await box.put('pending_cancellation_$pickingId', pendingCancellation);
    onPendingQueueChanged?.call();
  }

  Future<List<PendingValidation>> getPendingCancellations() async {
    if (!Hive.isBoxOpen(_pendingCancellationsBox)) {
      await Hive.openBox<PendingValidation>(_pendingCancellationsBox);
    }
    final box = Hive.box<PendingValidation>(_pendingCancellationsBox);
    return box.values.toList();
  }

  Future<void> clearPendingCancellation(int pickingId) async {
    final box = Hive.box<PendingValidation>(_pendingCancellationsBox);
    await box.delete('pending_cancellation_$pickingId');
  }

  Future<void> clearAllPendingCancellations() async {
    final box = Hive.box<PendingValidation>(_pendingCancellationsBox);
    await box.clear();
  }

  /// Queues an offline header edit for [pickingId].
  ///
  /// A later edit of the same picking is merged into the queued one, field by
  /// field, instead of replacing it, so earlier offline edits are not lost.
  /// The first edit records the picking's last known server `write_date`
  /// under [baseWriteDateKey]; merging keeps it, since that is what the
  /// edits were based on. A new edit also clears any [conflictKey].
  Future<void> savePendingUpdates(
    int pickingId,
    Map<String, dynamic> pickingData,
  ) async {
    final box = Hive.box<PendingUpdates>(_pendingUpdatesBox);
    final key = 'pending_updates_$pickingId';
    final existing = box.get(key)?.pickingData;

    final merged = <String, dynamic>{...?existing};
    pickingData.forEach((field, value) {
      if (field == 'updates') return;
      if (value != null || !merged.containsKey(field)) merged[field] = value;
    });
    merged['updates'] = <String, dynamic>{
      ...?_asMap(existing?['updates']),
      ...?_asMap(pickingData['updates']),
    };
    merged.remove(conflictKey);
    if (existing == null || !existing.containsKey(baseWriteDateKey)) {
      final base = getPickingWriteDate(pickingId);
      if (base != null) merged[baseWriteDateKey] = base;
    }

    await box.put(
      key,
      PendingUpdates(pickingId: pickingId, pickingData: merged),
    );
    onPendingQueueChanged?.call();
  }

  /// Replaces a queued header update as is, used by the sync to flag a
  /// conflict or to accept one.
  Future<void> replacePendingUpdates(
    int pickingId,
    Map<String, dynamic> pickingData,
  ) async {
    final box = Hive.box<PendingUpdates>(_pendingUpdatesBox);
    await box.put(
      'pending_updates_$pickingId',
      PendingUpdates(pickingId: pickingId, pickingData: pickingData),
    );
    onPendingQueueChanged?.call();
  }

  static Map<String, dynamic>? _asMap(dynamic value) =>
      value is Map ? Map<String, dynamic>.from(value) : null;

  Future<List<PendingUpdates>> getPendingUpdates() async {
    if (!Hive.isBoxOpen(_pendingUpdatesBox)) {
      await Hive.openBox<PendingUpdates>(_pendingUpdatesBox);
    }
    final box = Hive.box<PendingUpdates>(_pendingUpdatesBox);
    return box.values.toList();
  }

  Future<void> clearPendingUpdates(int pickingId) async {
    final box = Hive.box<PendingUpdates>(_pendingUpdatesBox);
    await box.delete('pending_updates_$pickingId');
  }

  Future<void> clearAllPendingUpdates() async {
    final box = Hive.box<PendingUpdates>(_pendingUpdatesBox);
    await box.clear();
  }

  static const String _pendingCreatesCounterBox = 'pending_creates_counter';

  /// Allocates a local id for an offline-created picking.
  ///
  /// Negative by design: real Odoo picking ids are always positive, so a local
  /// id can never be mistaken for a server one.
  Future<int> _getNextPendingCreateId() async {
    final counterBox = await Hive.openBox<int>(_pendingCreatesCounterBox);

    final counter = counterBox.get('counter', defaultValue: 0)!;
    final nextId = counter + 1;

    await counterBox.put('counter', nextId);

    return -nextId;
  }

  /// Saves a new picking creation request for offline queuing
  /// Uses auto-incrementing negative/local ID
  Future<void> savePendingCreates(Map<String, dynamic> pickingData) async {
    final box = Hive.box<PendingCreates>(_pendingCreatesBox);
    final localId = await _getNextPendingCreateId();

    final pendingCreates = PendingCreates(
      pickingId: localId,
      pickingData: pickingData,
    );

    await box.put('pending_creates_$localId', pendingCreates);
    onPendingQueueChanged?.call();
  }

  Future<List<PendingCreates>> getPendingCreates() async {
    if (!Hive.isBoxOpen(_pendingCreatesBox)) {
      await Hive.openBox<PendingCreates>(_pendingCreatesBox);
    }
    final box = Hive.box<PendingCreates>(_pendingCreatesBox);
    return box.values.whereType<PendingCreates>().toList();
  }

  /// Overwrites the stored payload of a queued create, used by the sync
  /// service to record partial progress so a retry resumes instead of
  /// creating the picking a second time.
  Future<void> updatePendingCreateData(
    int pickingId,
    Map<String, dynamic> pickingData,
  ) async {
    if (!Hive.isBoxOpen(_pendingCreatesBox)) {
      await Hive.openBox<PendingCreates>(_pendingCreatesBox);
    }
    final box = Hive.box<PendingCreates>(_pendingCreatesBox);
    final key = 'pending_creates_$pickingId';
    if (!box.containsKey(key)) return;
    await box.put(
      key,
      PendingCreates(pickingId: pickingId, pickingData: pickingData),
    );
  }

  Future<void> clearPendingCreates(int pickingId) async {
    final box = Hive.box<PendingCreates>(_pendingCreatesBox);
    await box.delete('pending_creates_$pickingId');
    onPendingQueueChanged?.call();
  }

  Future<void> clearAllPendingCreates() async {
    final box = Hive.box<PendingCreates>(_pendingCreatesBox);
    await box.clear();
  }

  /// Queues one product-line change for offline sync.
  ///
  /// Keyed by a unique id (not just [localId]/picking id) so that queuing
  /// multiple product-line edits on the *same* picking while offline (a
  /// normal workflow — e.g. editing quantities for several products on one
  /// delivery) doesn't overwrite earlier queued edits at the same Hive key.
  Future<void> savePendingProductUpdates(
    int localId,
    Map<String, dynamic> productData,
    String PickingName,
  ) async {
    final box = await Hive.openBox<ProductUpdates>(_productUpdatesBox);

    final productUpdates = ProductUpdates(
      pickingId: localId,
      pickingName: PickingName,
      productData: productData,
    );

    await box.put(
      'product_updates${localId}_${DateTime.now().microsecondsSinceEpoch}',
      productUpdates,
    );
    onPendingQueueChanged?.call();
  }

  Future<void> savePendingAttachment(PendingAttachment attachment) async {
    if (!Hive.isBoxOpen(_pendingAttachmentsBox)) {
      await Hive.openBox<PendingAttachment>(_pendingAttachmentsBox);
    }
    final box = Hive.box<PendingAttachment>(_pendingAttachmentsBox);
    await box.put('att_${DateTime.now().microsecondsSinceEpoch}', attachment);
    onPendingQueueChanged?.call();
  }

  Future<List<PendingAttachment>> getPendingAttachments() async {
    if (!Hive.isBoxOpen(_pendingAttachmentsBox)) {
      await Hive.openBox<PendingAttachment>(_pendingAttachmentsBox);
    }
    return Hive.box<PendingAttachment>(_pendingAttachmentsBox).values.toList();
  }

  Future<Map<dynamic, PendingAttachment>> getPendingAttachmentsMap() async {
    if (!Hive.isBoxOpen(_pendingAttachmentsBox)) {
      await Hive.openBox<PendingAttachment>(_pendingAttachmentsBox);
    }
    return Hive.box<PendingAttachment>(_pendingAttachmentsBox).toMap();
  }

  Future<void> clearPendingAttachmentByKey(dynamic key) async {
    final box = Hive.box<PendingAttachment>(_pendingAttachmentsBox);
    await box.delete(key);
    onPendingQueueChanged?.call();
  }

  /// Repoints attachments queued against a local (negative) picking id to the
  /// real id assigned by Odoo. Non-negative ids are already real server ids
  /// and must never be remapped.
  Future<void> remapPendingAttachmentsPickingId(int oldId, int newId) async {
    if (oldId >= 0) return;
    if (!Hive.isBoxOpen(_pendingAttachmentsBox)) {
      await Hive.openBox<PendingAttachment>(_pendingAttachmentsBox);
    }
    final box = Hive.box<PendingAttachment>(_pendingAttachmentsBox);
    for (final key in box.keys.toList()) {
      final att = box.get(key);
      if (att != null && att.pickingId == oldId) {
        await box.put(
          key,
          PendingAttachment(
            pickingId: newId,
            mimeType: att.mimeType,
            base64File: att.base64File,
            fileName: att.fileName,
            pickingName: att.pickingName,
          ),
        );
      }
    }
  }

  Future<List<ProductUpdates>> getPendingProductUpdates() async {
    if (!Hive.isBoxOpen(_productUpdatesBox)) {
      await Hive.openBox<ProductUpdates>(_productUpdatesBox);
    }
    final box = Hive.box<ProductUpdates>(_productUpdatesBox);
    return box.values.whereType<ProductUpdates>().toList();
  }

  /// Deprecated: entries are now keyed uniquely per queued edit, not per
  /// picking id, so this can no longer target a specific entry. Delete a
  /// queued [ProductUpdates] via its own `.delete()` (it's a `HiveObject`)
  /// instead. Kept only for API/mock compatibility.
  Future<void> clearPendingProductUpdates(int pickingId) async {
    final box = Hive.box<ProductUpdates>(_productUpdatesBox);
    await box.delete('product_updates$pickingId');
  }

  Future<void> clearAllPendingProductUpdates() async {
    final box = Hive.box<ProductUpdates>(_productUpdatesBox);
    await box.clear();
  }

  /// Replaces entire picking cache with new list
  Future<void> savePickings(List<Map<String, dynamic>> pickings) async {
    final box = Hive.box<PickingForm>(_pickingBoxName);
    await box.clear();
    await Hive.box<String>(_pickingWriteDatesBox).clear();
    await upsertPickings(pickings);
  }

  /// Adds or refreshes [pickings] in the cache, keeping the others.
  Future<void> upsertPickings(List<Map<String, dynamic>> pickings) async {
    final box = Hive.box<PickingForm>(_pickingBoxName);
    final writeDates = Hive.box<String>(_pickingWriteDatesBox);
    for (var picking in pickings) {
      await box.put('picking_${picking['id']}', PickingForm.fromJson(picking));
      final writeDate = picking['write_date'];
      if (writeDate is String && writeDate.isNotEmpty) {
        await writeDates.put('${picking['id']}', writeDate);
      }
    }
  }

  /// The server `write_date` of [pickingId] when it was last cached, if known.
  String? getPickingWriteDate(int pickingId) {
    if (!Hive.isBoxOpen(_pickingWriteDatesBox)) return null;
    return Hive.box<String>(_pickingWriteDatesBox).get('$pickingId');
  }

  Future<List<PickingForm>> getPickings() async {
    final box = Hive.box<PickingForm>(_pickingBoxName);
    return box.values.toList();
  }

  Future<PickingForm?> getPickingById(int id) async {
    final box = Hive.box<PickingForm>(_pickingBoxName);
    return box.get('picking_$id');
  }

  Future<void> savePartnerDetails(PartnerDetails details) async {
    final box = await _getBox<PartnerDetails>(_partnerDetailsBoxName);
    await box.put('partner_${details.id}', details);
  }

  Future<PartnerDetails?> getPartnerDetails(int id) async {
    final box = await _getBox<PartnerDetails>(_partnerDetailsBoxName);
    return box.get('partner_$id');
  }

  Future<void> saveReturnPickings(List<Map<String, dynamic>> pickings) async {
    final box = Hive.box<PickingForm>(_pickingReturnBoxName);
    await box.clear();
    for (var picking in pickings) {
      await box.put('picking_${picking['id']}', PickingForm.fromJson(picking));
    }
  }

  Future<List<PickingForm>> getReturnPickings() async {
    final box = Hive.box<PickingForm>(_pickingReturnBoxName);
    return box.values.toList();
  }

  Future<void> saveProducts(List<Map<String, dynamic>> products) async {
    final box = Hive.box<Product>(_productBoxName);
    await box.clear();
    for (var product in products) {
      await box.put('product_${product['id']}', Product.fromJson(product));
    }
  }

  Future<List<Product>> getProducts() async {
    final box = Hive.box<Product>(_productBoxName);
    return box.values.toList();
  }

  Future<void> savePartners(List<Map<String, dynamic>> partners) async {
    final box = Hive.box<Partner>(_partnerBoxName);
    await box.clear();
    for (var partner in partners) {
      await box.put('partner_${partner['id']}', Partner.fromJson(partner));
    }
  }

  Future<List<Partner>> getPartners() async {
    final box = Hive.box<Partner>(_partnerBoxName);
    return box.values.toList();
  }

  Future<void> saveUsers(List<Map<String, dynamic>> users) async {
    final box = Hive.box<User>(_userBoxName);
    await box.clear();
    for (var user in users) {
      await box.put('user_${user['id']}', User.fromJson(user));
    }
  }

  Future<List<User>> getUsers() async {
    final box = Hive.box<User>(_userBoxName);
    return box.values.toList();
  }

  Future<void> saveOperationTypes(
    List<Map<String, dynamic>> operationTypes,
  ) async {
    final box = Hive.box<OperationType>(_operationTypeBoxName);
    await box.clear();
    for (var operationType in operationTypes) {
      await box.put(
        'operationType_${operationType['id']}',
        OperationType.fromJson(operationType),
      );
    }
  }

  Future<List<OperationType>> getOperationTypes() async {
    final box = Hive.box<OperationType>(_operationTypeBoxName);
    return box.values.toList();
  }

  Future<void> saveStockMoves(List<Map<String, dynamic>> moves) async {
    final box = Hive.box<StockMove>(_moveBoxName);
    await box.clear();
    for (var move in moves) {
      await box.put('move_${move['id']}', StockMove.fromJson(move));
    }
  }

  Future<List<StockMove>> getStockMoves({int? pickingId}) async {
    final box = Hive.box<StockMove>(_moveBoxName);
    if (pickingId != null) {
      return box.values
          .where(
            (move) => move.pickingId != null && move.pickingId![0] == pickingId,
          )
          .toList();
    }
    return box.values.toList();
  }

  Future<Box<T>> _getBox<T>(String boxName) async {
    if (!Hive.isBoxOpen(boxName)) {
      return await Hive.openBox<T>(boxName);
    }
    return Hive.box<T>(boxName);
  }

  /// Clears **all** cached and pending data — use with caution (e.g. logout / reset)
  Future<void> clearAllData() async {
    await Hive.box<PickingForm>(_pickingBoxName).clear();
    await Hive.box<PickingForm>(_pickingReturnBoxName).clear();
    await Hive.box<Product>(_productBoxName).clear();
    await Hive.box<Partner>(_partnerBoxName).clear();
    await Hive.box<User>(_userBoxName).clear();
    await Hive.box<StockMove>(_moveBoxName).clear();
    await Hive.box<PendingValidation>(_pendingValidationsBox).clear();
    await Hive.box<PendingValidation>(_pendingCancellationsBox).clear();
    await Hive.box<PendingUpdates>(_pendingUpdatesBox).clear();
    await Hive.box<PendingCreates>(_pendingCreatesBox).clear();
    await Hive.box<ProductUpdates>(_productUpdatesBox).clear();
    await Hive.box<PendingAttachment>(_pendingAttachmentsBox).clear();
    await Hive.box<OperationType>(_operationTypeBoxName).clear();
    await Hive.box<PartnerDetails>(_partnerDetailsBoxName).clear();
  }
}
