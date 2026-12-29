import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../../../core/security/self_signed.dart';
import '../../../../shared/utils/globals.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../../core/company/session/company_session_manager.dart';
import '../models/picking_form.dart';
import '../models/product.dart';
import '../models/partner.dart';
import '../models/user.dart';
import '../models/stock_move.dart';
import '../models/detailed_operations.dart';
import 'hive_service.dart';
import '../../../../shared/utils/odoo_version.dart';

/// Service responsible for all Odoo RPC interactions related to stock pickings,
/// products, partners, users, and move lines in the picking form flow.
///
/// Features:
/// • Offline-aware: caches fetched data in Hive when online
/// • Version-aware: handles Odoo 19+ changes (e.g. stock.move 'name' field removal)
/// • Connectivity check before most operations
/// • Queues actions (validate, cancel, create, update) via Hive when offline
///
/// All methods are designed to fail gracefully (return empty list/false/null)
/// and log errors internally — UI should handle empty/error states.
class OdooPickingFormService {
  String url = "";
  int? userId;
  final HiveService _hiveService = HiveService();

  /// Initializes Odoo session — must be called before any RPC call
  ///
  /// Loads current session from `CompanySessionManager`.
  /// Throws exception if no active session exists.
  Future<void> initializeOdooClient() async {
    final session = await CompanySessionManager.getCurrentSession();
    if (session == null) throw Exception("No active session");
  }

  /// Checks both device connectivity and Odoo server reachability
  ///
  /// 1. Uses `connectivity_plus` to detect any network
  /// 2. Performs quick GET to `$url/web` with 5-second timeout
  /// 3. Stores latest URL from SharedPreferences
  ///
  /// Returns `true` only if both network exists and server responds 200 OK.
  /// Returns `true` when the device has a working internet connection.
  ///
  /// Two cheap checks, no Odoo-server round trip:
  ///   1. `connectivity_plus` — does the device have any active link
  ///      (Wi-Fi / mobile / ethernet)?
  ///   2. DNS lookup of a stable host (3s timeout) — does that link
  ///      actually reach the internet (catches captive portals etc.)?
  ///
  /// Previously this method pinged `<url>/web` with a 5s timeout. That
  /// caused false-negative "offline" classifications whenever the Odoo
  /// server was momentarily slow or returned a non-200 — pushing actions
  /// like cancel/validate into the offline-queue branch even on a live
  /// connection. The actual RPC that follows still surfaces real server
  /// failures via its own error handling, so checking server-side health
  /// up front isn't needed.
  Future<bool> checkNetworkConnectivity() async {
    try {
      final connectivityResult = await Connectivity().checkConnectivity();
      if (!connectivityResult.any((r) => r != ConnectivityResult.none)) {
        return false;
      }
      final result = await InternetAddress.lookup(
        'example.com',
      ).timeout(const Duration(seconds: 3));
      return result.isNotEmpty && result.first.rawAddress.isNotEmpty;
    } on SocketException {
      return false;
    } on TimeoutException {
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Loads a single picking by ID with all necessary fields
  ///
  /// Fetches detailed picking record from `stock.picking` model.
  /// Field list is version-aware (adds `group_id` for < v19).
  /// On success: caches the picking in Hive.
  ///
  /// Returns list with one `PickingForm` or empty list on failure/error.
  Future<List<PickingForm>> loadPickings(int pickingId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      userId = prefs.getInt('userId') ?? 0;
      int version = prefs.getInt('version') ?? 0;

      List<String> pickingFields = [
        'id',
        'name',
        'partner_id',
        'picking_type_id',
        'scheduled_date',
        'date_deadline',
        'date_done',
        'products_availability',
        'origin',
        'state',
        'is_locked',
        'note',
        'move_type',
        'user_id',
        'company_id',
        'return_count',
        'return_ids',
        'show_check_availability',
        'picking_type_code',
        'location_id',
        'location_dest_id',
        'backorder_id',
        'write_date',
      ];
      if (version < 19) {
        pickingFields.addAll(['group_id']);
      }
      final pickingsItems =
          await CompanySessionManager.callKwWithCompany({
                'model': 'stock.picking',
                'method': 'search_read',
                'args': [
                  [
                    ['id', '=', pickingId],
                  ],
                ],
                'kwargs': {'fields': pickingFields},
              })
              as List<dynamic>?;

      if (pickingsItems != null) {
        await _hiveService.upsertPickings(
          List<Map<String, dynamic>>.from(pickingsItems),
        );
        return pickingsItems.map((item) => PickingForm.fromJson(item)).toList();
      }
      return [];
    } catch (e) {
      return [];
    }
  }

  /// Loads all visible products (`product.product`) from Odoo
  ///
  /// No domain filter — fetches everything the user has access to.
  /// Caches full list in Hive on success.
  ///
  /// Returns parsed `Product` list or empty on error.
  Future<List<Product>> loadProducts() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      userId = prefs.getInt('userId') ?? 0;

      final List<Map<String, dynamic>> productItems =
          (await CompanySessionManager.callKwWithCompany({
            'model': 'product.product',
            'method': 'search_read',
            'args': [[]],
            'kwargs': {
              'fields': ['id', 'display_name', 'uom_id', 'image_1920'],
            },
          }))?.cast<Map<String, dynamic>>() ??
          [];

      if (productItems.isNotEmpty) {
        await _hiveService.saveProducts(productItems);
        return productItems.map((item) => Product.fromJson(item)).toList();
      }
      return await _hiveService.getProducts();
    } catch (_) {
      return await _hiveService.getProducts();
    }
  }

  /// Loads active `stock.picking.type` records (Operation Types) and
  /// caches them for offline use. Returns maps shaped for
  /// `InfoRow.dropdownItems` with `id`, `name` (display_name), and
  /// flattened default source / destination location ids.
  Future<List<Map<String, dynamic>>> loadOperationTypes() async {
    try {
      final result = await CompanySessionManager.callKwWithCompany({
        'model': 'stock.picking.type',
        'method': 'search_read',
        'args': [
          [
            ['active', '=', true],
          ],
        ],
        'kwargs': {
          'fields': [
            'id',
            'display_name',
            'default_location_src_id',
            'default_location_dest_id',
          ],
        },
      });

      final rows =
          (result as List?)?.cast<Map<String, dynamic>>() ??
          const <Map<String, dynamic>>[];

      int? extractId(dynamic raw) {
        if (raw is List && raw.isNotEmpty && raw.first is int) {
          return raw.first as int;
        }
        return null;
      }

      final normalised = rows.map<Map<String, dynamic>>((row) {
        final raw = row['display_name'];
        final display = (raw is String && raw.isNotEmpty) ? raw : row['name'];
        return {
          'id': row['id'],
          'name': display,
          'default_location_src_id': row['default_location_src_id'],
          'default_location_dest_id': row['default_location_dest_id'],
          'default_location_src_id_int': extractId(
            row['default_location_src_id'],
          ),
          'default_location_dest_id_int': extractId(
            row['default_location_dest_id'],
          ),
        };
      }).toList();

      if (normalised.isNotEmpty) {
        await _hiveService.saveOperationTypes(normalised);
      }
      return normalised.isNotEmpty
          ? normalised
          : await loadOperationTypesFromCache();
    } catch (_) {
      return await loadOperationTypesFromCache();
    }
  }

  /// Loads operation types from the local Hive cache, used as the
  /// offline fallback for the operation type dropdown.
  Future<List<Map<String, dynamic>>> loadOperationTypesFromCache() async {
    final cached = await _hiveService.getOperationTypes();
    return cached
        .map<Map<String, dynamic>>(
          (o) => {
            'id': o.id,
            'name': o.name,
            'default_location_src_id_int': o.defaultLocationSrcId,
            'default_location_dest_id_int': o.defaultLocationDestId,
          },
        )
        .toList();
  }

  /// Loads all visible partners (`res.partner`) — customers, suppliers, contacts
  ///
  /// No domain — returns everything accessible to current user.
  /// Saves to Hive for offline use.
  Future<List<Partner>> loadPartners() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      userId = prefs.getInt('userId') ?? 0;
      final partnerItems =
          await CompanySessionManager.callKwWithCompany({
                'model': 'res.partner',
                'method': 'search_read',
                'args': [[]],
                'kwargs': {
                  'fields': ['id', 'display_name'],
                },
              })
              as List<dynamic>?;

      if (partnerItems != null && partnerItems.isNotEmpty) {
        await _hiveService.savePartners(
          List<Map<String, dynamic>>.from(partnerItems),
        );
        return partnerItems.map((item) => Partner.fromJson(item)).toList();
      }
      return await _hiveService.getPartners();
    } catch (_) {
      return await _hiveService.getPartners();
    }
  }

  /// Loads detailed address + image for a single partner
  ///
  /// Fetches specific fields: street, city, zip, state, country, image_1920.
  /// Builds formatted address string from parts.
  ///
  /// Returns map with `address` and `image_1920` or `null` on failure.
  Future<Map<String, dynamic>?> loadPartnerDetails(id) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      userId = prefs.getInt('userId') ?? 0;

      final partnerItems =
          await CompanySessionManager.callKwWithCompany({
                'model': 'res.partner',
                'method': 'search_read',
                'args': [
                  [
                    ['id', '=', id],
                  ],
                ],
                'kwargs': {
                  'fields': [
                    'id',
                    'display_name',
                    'street',
                    'street2',
                    'city',
                    'state_id',
                    'zip',
                    'country_id',
                    'image_1920',
                  ],
                  'limit': 1,
                },
              })
              as List<dynamic>?;

      if (partnerItems != null && partnerItems.isNotEmpty) {
        final partner = partnerItems.first;
        final addressParts =
            [
                  partner['street'],
                  partner['street2'],
                  partner['city'],
                  partner['zip'],
                  cleanOdooValue(partner['state_id'], fallback: ''),
                  cleanOdooValue(partner['country_id'], fallback: ''),
                ]
                .where(
                  (part) =>
                      part != null &&
                      part != false &&
                      part.toString().trim().isNotEmpty &&
                      part.toString().toLowerCase() != 'false',
                )
                .toList();

        final address = addressParts.isNotEmpty ? addressParts.join(', ') : '';
        final image = odooBinaryContent(partner['image_1920']);

        return {'address': address, 'image_1920': image};
      }

      return null;
    } catch (e) {
      return null;
    }
  }

  /// Loads all visible users (`res.users`)
  ///
  /// Used mainly for assigning responsible user to pickings.
  /// Caches full list in Hive.
  Future<List<User>> loadUsers() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      userId = prefs.getInt('userId') ?? 0;
      final userItems =
          await CompanySessionManager.callKwWithCompany({
                'model': 'res.users',
                'method': 'search_read',
                'args': [[]],
                'kwargs': {
                  'fields': ['id', 'display_name'],
                },
              })
              as List<dynamic>?;
      if (userItems != null) {
        await _hiveService.saveUsers(
          List<Map<String, dynamic>>.from(userItems),
        );
        return userItems.map((item) => User.fromJson(item)).toList();
      }
      return [];
    } catch (e) {
      return [];
    }
  }

  /// Loads all stock moves belonging to a picking.
  ///
  /// Filters by `picking_id == pickingId` and caches results in Hive.
  ///
  /// Field notes:
  ///   • the UoM Many2one on stock.move is `product_uom` up to Odoo 19 and
  ///     `uom_id` from 20 — never `product_uom_id`, which is stock.move.line
  ///   • `quantity`     — done/reserved qty in Odoo 16+ (quantity_done was removed)
  ///   • `lot_id` and `quantity_product_uom` live on stock.move.line, not stock.move
  ///
  /// Throws on RPC failure so the caller can surface the error to the user.
  Future<List<StockMove>> loadProductMoves(int pickingId) async {
    final prefs = await SharedPreferences.getInstance();
    userId = prefs.getInt('userId') ?? 0;
    final uomField = stockMoveUomField(prefs.getInt('version') ?? 0);

    try {
      final moveItems =
          await CompanySessionManager.callKwWithCompany({
                'model': 'stock.move',
                'method': 'search_read',
                'args': [
                  [
                    ['picking_id', '=', pickingId],
                  ],
                ],
                'kwargs': {
                  'fields': [
                    'id',
                    'product_id',
                    'product_uom_qty',
                    uomField,
                    'quantity',
                    'picking_id',
                    'location_id',
                  ],
                },
              })
              as List<dynamic>?;

      if (moveItems != null) {
        await _hiveService.saveStockMoves(
          List<Map<String, dynamic>>.from(moveItems),
        );
        return moveItems.map((item) => StockMove.fromJson(item)).toList();
      }
      return [];
    } catch (_) {
      rethrow;
    }
  }

  /// Loads the lot/serial numbers recorded against each move of a picking.
  ///
  /// Keyed by `stock.move` id, because one move can carry several move lines —
  /// 40 units drawn from three lots, or one line per serial on a
  /// serial-tracked product — so a move maps to a list of lots, never to one.
  ///
  /// Only lines that carry a lot are requested, so an empty map is the honest
  /// answer for a picking that tracks nothing. Returns `null` when the fetch
  /// failed, which callers must treat as "unknown" rather than "no lots":
  /// showing a blank lot against a tracked product is worse than showing none.
  ///
  /// Field notes: `move_id` and `lot_id` are the only fields read, and both
  /// keep their names across every Odoo version the app supports. Odoo rejects
  /// the whole call if any requested field is missing, so the narrow selection
  /// is deliberate.
  /// Reads the `stock.move.line` records of [pickingId] — Odoo's "Detailed
  /// Operations": which bin each product was actually picked from, its
  /// lot/serial, and the quantity done.
  ///
  /// Always fetched from the server, never from Hive. The earlier version of
  /// this screen read a cached `move_lines` box, which is what showed three
  /// lines for a picking that had one; a detail view the user opens to check
  /// what really happened has to show what the server really holds.
  ///
  /// Returns null when the read fails, so the caller can tell "this picking
  /// has no move lines" apart from "we could not reach the server" — the
  /// previous version returned an empty list for both.
  ///
  /// Every field named here exists on `stock.move.line` in Odoo 17-20
  /// (verified against each version's `addons/stock/models/stock_move_line.py`),
  /// so no version guard is needed.
  Future<List<Map<String, dynamic>>?> loadStockMoveLines(int pickingId) async {
    try {
      final moveLines = await CompanySessionManager.callKwWithCompany({
        'model': 'stock.move.line',
        'method': 'search_read',
        'args': [
          [
            ['picking_id', '=', pickingId],
          ],
        ],
        'kwargs': {
          'fields': [
            'product_id',
            'location_id',
            'lot_id',
            'quantity_product_uom',
          ],
        },
      });

      return List<Map<String, dynamic>>.from(moveLines ?? []);
    } catch (e) {
      return null;
    }
  }

  Future<Map<int, List<String>>?> loadMoveLineLots(int pickingId) async {
    try {
      final moveLines = await CompanySessionManager.callKwWithCompany({
        'model': 'stock.move.line',
        'method': 'search_read',
        'args': [
          [
            ['picking_id', '=', pickingId],
            ['lot_id', '!=', false],
          ],
        ],
        'kwargs': {
          'fields': ['move_id', 'lot_id'],
        },
      });

      final lots = <int, List<String>>{};
      for (final line in List<Map<String, dynamic>>.from(moveLines ?? [])) {
        final move = line['move_id'];
        final lot = line['lot_id'];
        if (move is! List || move.isEmpty || move.first is! int) continue;
        if (lot is! List || lot.length < 2) continue;
        lots
            .putIfAbsent(move.first as int, () => <String>[])
            .add(lot[1].toString());
      }
      return lots;
    } catch (e) {
      return null;
    }
  }

  /// Fields of each model the Detailed Operations screen reads. Every one
  /// exists under the same name in Odoo 17, 18, 19 and 20 (checked against
  /// each version's `stock_move.py`, `stock_move_line.py`, `stock_quant.py`).
  static const detailedMoveFields = [
    'product_id',
    'location_id',
    'product_uom_qty',
    'quantity',
    'has_tracking',
    'show_quant',
    'show_lots_m2o',
  ];
  static const detailedLineFields = [
    'move_id',
    'product_id',
    'location_id',
    'lot_id',
    'package_id',
    'owner_id',
    'quantity',
  ];
  static const pickFromFields = [
    'location_id',
    'lot_id',
    'package_id',
    'owner_id',
    'available_quantity',
  ];

  /// Reads what Odoo's Detailed Operations shows for [pickingId]: the
  /// picking's state, its product lines (`stock.move`) and their move lines
  /// (`stock.move.line`). Always live from the server.
  ///
  /// Returns null when the read fails, so the screen can say "could not
  /// load" rather than "no lines".
  Future<DetailedOperations?> loadDetailedOperations(int pickingId) async {
    try {
      final picking = await CompanySessionManager.callKwWithCompany({
        'model': 'stock.picking',
        'method': 'read',
        'args': [
          [pickingId],
          ['state', 'company_id'],
        ],
        'kwargs': {},
      });
      final moves = await CompanySessionManager.callKwWithCompany({
        'model': 'stock.move',
        'method': 'search_read',
        'args': [
          [
            ['picking_id', '=', pickingId],
            ['state', '!=', 'cancel'],
          ],
        ],
        'kwargs': {'fields': detailedMoveFields},
      });
      final lines = await CompanySessionManager.callKwWithCompany({
        'model': 'stock.move.line',
        'method': 'search_read',
        'args': [
          [
            ['picking_id', '=', pickingId],
          ],
        ],
        'kwargs': {'fields': detailedLineFields},
      });

      final head = (picking is List && picking.isNotEmpty)
          ? Map<String, dynamic>.from(picking.first as Map)
          : <String, dynamic>{};
      return DetailedOperations(
        pickingState: head['state'] is String ? head['state'] as String : '',
        companyId: m2oId(head['company_id']),
        moves: [
          for (final m in List<Map<String, dynamic>>.from(moves ?? []))
            DetailedMove.fromJson(m),
        ],
        lines: [
          for (final l in List<Map<String, dynamic>>.from(lines ?? []))
            DetailedLine.fromJson(l),
        ],
      );
    } catch (e) {
      return null;
    }
  }

  /// The stock Odoo offers in "Pick From" for a line of [move]: quants of
  /// the product in the move's source location or below it — Odoo's own
  /// `quant_id` domain, identical in 17-20 — leaving out empty ones.
  /// Throws on RPC failure.
  Future<List<PickFromOption>> loadPickFromOptions(DetailedMove move) async {
    final quants = await CompanySessionManager.callKwWithCompany({
      'model': 'stock.quant',
      'method': 'search_read',
      'args': [
        [
          ['product_id', '=', move.productId],
          if (move.locationId != null)
            ['location_id', 'child_of', move.locationId],
          ['quantity', '>', 0],
        ],
      ],
      'kwargs': {'fields': pickFromFields},
    });
    return [
      for (final q in List<Map<String, dynamic>>.from(quants ?? []))
        PickFromOption.fromJson(q),
    ];
  }

  /// The lots Odoo offers in the Lot/Serial column when "Pick From" is not
  /// shown: the product's lots in the picking's company or no company —
  /// Odoo's `lot_id` domain on the line. Returns `[id, name]` pairs.
  /// Throws on RPC failure.
  Future<List<MapEntry<int, String>>> loadLots(
    DetailedMove move,
    int? companyId,
  ) async {
    final lots = await CompanySessionManager.callKwWithCompany({
      'model': 'stock.lot',
      'method': 'search_read',
      'args': [
        [
          ['product_id', '=', move.productId],
          if (companyId != null) ...[
            '|',
            ['company_id', '=', companyId],
            ['company_id', '=', false],
          ],
        ],
      ],
      'kwargs': {
        'fields': ['name'],
      },
    });
    return [
      for (final l in List<Map<String, dynamic>>.from(lots ?? []))
        if (l['id'] is int && l['name'] is String)
          MapEntry(l['id'] as int, l['name'] as String),
    ];
  }

  /// Writes [values] on a move line. Changing `lot_id`, `location_id`,
  /// `package_id` or `owner_id` makes Odoo release the old reservation and
  /// reserve the new stock itself. `picked` is never written, so validation
  /// behaves as it does on the web when nothing is ticked. Throws on failure.
  Future<void> updateMoveLine(int lineId, Map<String, dynamic> values) async {
    await CompanySessionManager.callKwWithCompany({
      'model': 'stock.move.line',
      'method': 'write',
      'args': [
        [lineId],
        values,
      ],
      'kwargs': {},
    });
  }

  /// Odoo's "Add a line" on a product line. Odoo fills in the destination,
  /// the unit, the company and `picked` from the move, and reserves the
  /// stock. Throws on failure.
  Future<void> createMoveLine({
    required DetailedMove move,
    required int pickingId,
    required double quantity,
    Map<String, dynamic> values = const {},
  }) async {
    await CompanySessionManager.callKwWithCompany({
      'model': 'stock.move.line',
      'method': 'create',
      'args': [
        {
          'move_id': move.id,
          'picking_id': pickingId,
          'product_id': move.productId,
          'quantity': quantity,
          ...values,
        },
      ],
      'kwargs': {},
    });
  }

  /// Removes a move line, as the trash icon on Odoo's Detailed Operations.
  /// Throws on failure.
  Future<void> deleteMoveLine(int lineId) async {
    await CompanySessionManager.callKwWithCompany({
      'model': 'stock.move.line',
      'method': 'unlink',
      'args': [
        [lineId],
      ],
      'kwargs': {},
    });
  }

  /// Loads return pickings (reverse transfers) linked to this picking
  ///
  /// First reads `return_ids` from source picking, then fetches those records.
  /// Returns minimal fields: name, partner, scheduled date, origin, state.
  Future<List<Map<String, dynamic>>> loadReturnPickings(int pickingId) async {
    try {
      final returnData = await CompanySessionManager.callKwWithCompany({
        'model': 'stock.picking',
        'method': 'search_read',
        'args': [
          [
            ['id', '=', pickingId],
          ],
        ],
        'kwargs': {
          'fields': ['return_ids'],
        },
      });

      if (returnData != null && returnData.isNotEmpty) {
        final List<dynamic> returnIds = returnData[0]['return_ids'] ?? [];
        if (returnIds.isNotEmpty) {
          final returnFilteredData =
              await CompanySessionManager.callKwWithCompany({
                'model': 'stock.picking',
                'method': 'search_read',
                'args': [
                  [
                    ['id', 'in', returnIds],
                  ],
                ],
                'kwargs': {
                  'fields': [
                    'name',
                    'partner_id',
                    'scheduled_date',
                    'origin',
                    'state',
                  ],
                },
              });
          return List<Map<String, dynamic>>.from(returnFilteredData ?? []);
        }
      }
      return [];
    } catch (e) {
      return [];
    }
  }

  /// Updates an existing stock move's product and quantity. Locations
  /// are intentionally not written — the move inherits them from its
  /// picking. Throws on RPC failure.
  Future<void> updateProductMove(
    int moveId,
    int productId,
    double quantity,
  ) async {
    await CompanySessionManager.callKwWithCompany({
      'model': 'stock.move',
      'method': 'write',
      'args': [
        [moveId],
        {'product_id': productId, 'quantity': quantity},
      ],
      'kwargs': {},
    });
  }

  /// Deletes a stock move line from the picking
  ///
  /// Uses `unlink()` on `stock.move`.
  /// Returns `true` if operation succeeded.
  Future<bool> deleteProductMove(int moveId, int pickingId) async {
    try {
      final response = await CompanySessionManager.callKwWithCompany({
        'model': 'stock.move',
        'method': 'unlink',
        'args': [
          [moveId],
        ],
        'kwargs': {},
      });
      return response != null;
    } catch (e) {
      return false;
    }
  }

  /// Validates (processes) the picking — equivalent to "Validate" button
  ///
  /// Calls `stock.picking.button_validate()`.
  /// May return a wizard action (Map) — backorder, immediate transfer,
  /// SMS confirmation, scrap warning, etc. — when Odoo needs user input.
  /// Returns `true` on a direct success, the action Map when a wizard is
  /// needed, and rethrows the original exception on failure so the caller
  /// can surface the actual Odoo UserError text.
  Future<dynamic> validatePicking(int pickingId) async {
    final validate = await CompanySessionManager.callKwWithCompany({
      'model': 'stock.picking',
      'method': 'button_validate',
      'args': [
        [pickingId],
      ],
      'kwargs': {},
    });

    if (validate is Map &&
        (validate['type'] == 'ir.actions.act_window' ||
            validate['type'] == 'ir.actions.client')) {
      return validate;
    }

    return validate == null || validate == true || validate is! Map;
  }

  /// Triggers stock reservation / availability check
  ///
  /// Calls `action_assign()` on the picking.
  /// Updates reserved quantities if possible.
  Future<bool> checkAvailability(int pickingId) async {
    try {
      final validate = await CompanySessionManager.callKwWithCompany({
        'model': 'stock.picking',
        'method': 'action_assign',
        'args': [
          [pickingId],
        ],
        'kwargs': {},
      });
      return validate != null;
    } catch (e) {
      return false;
    }
  }

  /// Confirms the picking (moves from Draft → Waiting/Ready).
  ///
  /// Calls `action_confirm()`. Odoo returns `True` on success — older builds
  /// returned `None`. We treat both as a clean confirm and also pass
  /// through wizard responses (rare for confirm but possible via custom
  /// modules). Throws on RPC failure so the caller can surface the actual
  /// UserError instead of a generic "Failed" snackbar.
  Future<dynamic> markAsTodoPicking(int pickingId) async {
    final confirm = await CompanySessionManager.callKwWithCompany({
      'model': 'stock.picking',
      'method': 'action_confirm',
      'args': [
        [pickingId],
      ],
      'kwargs': {},
    });

    if (confirm is Map &&
        (confirm['type'] == 'ir.actions.act_window' ||
            confirm['type'] == 'ir.actions.client')) {
      return confirm;
    }
    return confirm == null || confirm == true || confirm is! Map;
  }

  /// Cancels the entire picking via `action_cancel()`. Throws on failure so
  /// the caller can surface the actual Odoo error (e.g. a wizard prompt
  /// requesting confirmation for cancelling done moves).
  Future<dynamic> cancelPicking(int pickingId) async {
    final cancel = await CompanySessionManager.callKwWithCompany({
      'model': 'stock.picking',
      'method': 'action_cancel',
      'args': [
        [pickingId],
      ],
      'kwargs': {},
    });

    if (cancel is Map &&
        (cancel['type'] == 'ir.actions.act_window' ||
            cancel['type'] == 'ir.actions.client')) {
      return cancel;
    }
    return cancel == null || cancel == true || cancel is! Map;
  }

  /// Adds a new stock move line to the picking. Version-aware: Odoo 19
  /// dropped the `name` field on `stock.move`. Throws on RPC failure so
  /// the caller can surface the error.
  ///
  /// Bug fix: for pickings already past draft (confirmed/waiting/assigned),
  /// a bare `stock.move.create` leaves the new move in `draft` state. The
  /// picking form view in Odoo filters its operations table on confirmed
  /// moves, so the freshly-created draft move never shows up in the web
  /// backend until the picking is re-fetched and the state is recomputed.
  /// Subsequent picking-level actions (`action_confirm`, `button_validate`)
  /// also raise UserErrors because they refuse to touch an orphaned draft
  /// move attached to a non-draft picking.
  ///
  /// To match the Odoo form-view workflow we transition the new move into
  /// the same state family as the picking by calling `_action_confirm` on
  /// it. This also runs Odoo's merge logic (duplicate-product lines get
  /// summed into a single move), triggers reservations on assigned
  /// pickings, and makes the move immediately visible everywhere.
  Future<int> addProductToLine(
    int pickingId,
    int productId,
    String productName,
    int selectedPickingUom,
    double quantity,
    int locationId,
    int locationDestId, {
    String? pickingState,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final int version = prefs.getInt('version') ?? 0;

    final pickingRead = await CompanySessionManager.callKwWithCompany({
      'model': 'stock.picking',
      'method': 'read',
      'args': [
        [pickingId],
        ['company_id', 'location_id', 'location_dest_id'],
      ],
      'kwargs': {},
    });

    int? freshCompanyId;
    int freshLocationId = locationId;
    int freshLocationDestId = locationDestId;
    if (pickingRead is List && pickingRead.isNotEmpty) {
      final row = pickingRead.first as Map<String, dynamic>;
      int? extractId(dynamic raw) {
        if (raw is List && raw.isNotEmpty && raw.first is int) {
          return raw.first as int;
        }
        return null;
      }

      freshCompanyId = extractId(row['company_id']);
      freshLocationId = extractId(row['location_id']) ?? locationId;
      freshLocationDestId =
          extractId(row['location_dest_id']) ?? locationDestId;
    }

    final payload = <String, dynamic>{
      if (version < 19) 'name': productName,
      'product_id': productId,
      'product_uom_qty': quantity,
      stockMoveUomField(version): selectedPickingUom,
      'picking_id': pickingId,
      'location_id': freshLocationId,
      'location_dest_id': freshLocationDestId,
      if (freshCompanyId != null) 'company_id': freshCompanyId,
    };

    final createMove = await CompanySessionManager.callKwWithCompany({
      'model': 'stock.move',
      'method': 'create',
      'args': [payload],
      'kwargs': {},
    }, companyId: freshCompanyId);

    int? newMoveId;
    if (createMove is int) newMoveId = createMove;
    if (createMove is List &&
        createMove.isNotEmpty &&
        createMove.first is int) {
      newMoveId = createMove.first as int;
    }
    if (newMoveId == null) {
      throw Exception(
        'Odoo did not return a valid stock.move id (got: $createMove)',
      );
    }

    const stateNeedsConfirm = {
      'confirmed',
      'waiting',
      'partially_available',
      'assigned',
    };
    if (pickingState != null && stateNeedsConfirm.contains(pickingState)) {
      try {
        await CompanySessionManager.callKwWithCompany({
          'model': 'stock.picking',
          'method': 'action_confirm',
          'args': [
            [pickingId],
          ],
          'kwargs': {
            'context': {'skip_zero_demand_check': true},
          },
        }, companyId: freshCompanyId);
      } catch (_) {
        rethrow;
      }
    }

    return newMoveId;
  }

  /// Fetches the source and destination location IDs for a given
  /// picking. Either may be `null` if the picking has no value set.
  Future<({int? locationId, int? locationDestId})> getPickingLocations(
    int pickingId,
  ) async {
    final result = await CompanySessionManager.callKwWithCompany({
      'model': 'stock.picking',
      'method': 'read',
      'args': [
        [pickingId],
        ['location_id', 'location_dest_id'],
      ],
      'kwargs': {},
    });

    if (result is! List || result.isEmpty) {
      throw Exception('Picking $pickingId not found');
    }
    final row = result.first as Map<String, dynamic>;

    int? extractId(dynamic raw) {
      if (raw is List && raw.isNotEmpty && raw.first is int) {
        return raw.first as int;
      }
      return null;
    }

    return (
      locationId: extractId(row['location_id']),
      locationDestId: extractId(row['location_dest_id']),
    );
  }

  /// Saves changes to picking header fields
  ///
  /// Calls `stock.picking.write()` with the updates map.
  /// Returns `true` if write succeeded.
  Future<bool> saveChanges(int pickingId, Map<String, dynamic> updates) async {
    try {
      final response = await CompanySessionManager.callKwWithCompany({
        'model': 'stock.picking',
        'method': 'write',
        'args': [
          [pickingId],
          updates,
        ],
        'kwargs': {},
      });
      return response != null && response != false;
    } catch (_) {
      return false;
    }
  }

  /// The picking's current server `write_date`, or null if it could not be
  /// read (offline, deleted, or no access).
  Future<String?> fetchWriteDate(int pickingId) async {
    try {
      final rows = await CompanySessionManager.callKwWithCompany({
        'model': 'stock.picking',
        'method': 'read',
        'args': [
          [pickingId],
        ],
        'kwargs': {
          'fields': ['write_date'],
        },
      });
      if (rows is List && rows.isNotEmpty) {
        final value = rows.first['write_date'];
        if (value is String && value.isNotEmpty) return value;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Duplicates a picking, returning the new record's id.
  ///
  /// Plain ORM `copy()`, as Odoo's own Duplicate does — `stock.picking` adds
  /// no override. Fields marked `copy=False` (name, state, date_done,
  /// signature, is_locked) are left behind, so the copy arrives as a fresh
  /// draft with its own sequence number and the moves carried over.
  Future<int?> duplicatePicking(int pickingId) async {
    final created = await CompanySessionManager.callKwWithCompany({
      'model': 'stock.picking',
      'method': 'copy',
      'args': [
        [pickingId],
      ],
      'kwargs': {},
    });
    if (created is int) return created;
    if (created is List && created.isNotEmpty && created.first is int) {
      return created.first as int;
    }
    if (created is double) return created.toInt();
    return null;
  }

  /// Flips `is_locked` on the picking, Odoo's Lock / Unlock button.
  ///
  /// The method toggles rather than taking a value
  /// (`stock/models/stock_picking.py: action_toggle_is_locked`), so the
  /// caller must know the current state before offering the action.
  Future<void> toggleLock(int pickingId) async {
    await CompanySessionManager.callKwWithCompany({
      'model': 'stock.picking',
      'method': 'action_toggle_is_locked',
      'args': [
        [pickingId],
      ],
      'kwargs': {},
    });
  }

  /// Whether this user may lock or unlock transfers.
  ///
  /// Odoo puts both buttons behind `stock.group_stock_manager`, so a plain
  /// stock user never sees them and the app must not offer them either.
  /// Deliberately not cached: an administrator can grant or revoke the group
  /// while the app is running, and a stale `false` silently hides the action
  /// with no way for the user to tell why. One `has_group` call rides along
  /// in the same parallel batch as the rest of the picking load.
  Future<bool> isStockManager() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final major = prefs.getInt('version') ?? 0;
      final uid = prefs.getInt('userId') ?? 0;
      final result = await CompanySessionManager.callKwWithCompany({
        'model': 'res.users',
        'method': 'has_group',
        'args': major >= 18
            ? [uid, 'stock.group_stock_manager']
            : ['stock.group_stock_manager'],
        'kwargs': {},
      });
      return result == true;
    } catch (_) {
      return false;
    }
  }

  /// Odoo's `do_print_picking`: flags the transfer as printed.
  ///
  /// Called before fetching the Picking Operations report so the `printed`
  /// flag matches what Odoo sets when its own Print button is used. The
  /// action it returns is ignored — the PDF is fetched over HTTP instead.
  Future<void> markPickingPrinted(int pickingId) async {
    await CompanySessionManager.callKwWithCompany({
      'model': 'stock.picking',
      'method': 'do_print_picking',
      'args': [
        [pickingId],
      ],
      'kwargs': {},
    });
  }

  /// Downloads one of Odoo's picking reports as PDF bytes.
  ///
  /// [reportName] is the QWeb template Odoo registers on `ir.actions.report`:
  /// `stock.report_deliveryslip` (Delivery Slip) or `stock.report_picking`
  /// (Picking Operations) — the same two Odoo offers under its own Print
  /// menu (`addons/stock/report/stock_report_views.xml`).
  ///
  /// Rendering happens server side through `/report/pdf/...`, which is a
  /// plain authenticated GET rather than JSON-RPC, so it carries the session
  /// cookie by hand and goes through the shared client that tolerates
  /// self-signed certificates.
  ///
  /// Returns `null` when the session is missing or the server answers with
  /// anything that is not a PDF — an expired session returns the login page
  /// with a 200, so the magic bytes are checked rather than the status.
  Future<({Uint8List? bytes, String? error})> downloadPickingReport(
    int pickingId,
    String reportName,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final baseUrl = (prefs.getString('url') ?? '').trim().replaceAll(
        RegExp(r'/+$'),
        '',
      );
      final sessionId = prefs.getString('sessionId') ?? '';
      if (baseUrl.isEmpty || sessionId.isEmpty) {
        return (bytes: null, error: 'Not signed in.');
      }

      final uri = Uri.parse('$baseUrl/report/pdf/$reportName/$pickingId');
      final response = await ioClient
          .get(
            uri,
            headers: {
              'Cookie': 'session_id=$sessionId',
              ...skipSessionRotationHeader,
            },
          )
          .timeout(const Duration(seconds: 60));

      final bytes = response.bodyBytes;
      final isPdf =
          bytes.length > 4 &&
          bytes[0] == 0x25 &&
          bytes[1] == 0x50 &&
          bytes[2] == 0x44 &&
          bytes[3] == 0x46;
      if (isPdf) return (bytes: bytes, error: null);

      return (bytes: null, error: _describeReportFailure(response));
    } catch (e) {
      return (bytes: null, error: e.toString());
    }
  }

  /// Pulls something readable out of a failed report response.
  String _describeReportFailure(http.Response response) {
    final body = response.body;
    final match = RegExp(
      r'<title>(.*?)</title>|"message"\s*:\s*"(.*?)"',
      dotAll: true,
    ).firstMatch(body);
    final detail = (match?.group(1) ?? match?.group(2) ?? '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final head = 'Server returned ${response.statusCode}';
    return detail.isEmpty ? head : '$head: $detail';
  }

  /// Whether this user may sign deliveries at all.
  ///
  /// Odoo puts its Sign widget behind `stock.group_stock_sign_delivery`,
  /// which the "Signature" checkbox in Inventory settings implies. With that
  /// setting off nobody sees the button in Odoo, so the app must not offer
  /// one either.
  ///
  /// `has_group` takes the user id from Odoo 18 on, matching how the rest of
  /// the app calls it.
  ///
  /// Not cached, for the same reason as [isStockManager]: ticking Inventory's
  /// Signature setting takes effect immediately in Odoo, and a cached `false`
  /// would keep the action hidden until the app process was killed.
  Future<bool> canSignDeliveries() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final major = prefs.getInt('version') ?? 0;
      final uid = prefs.getInt('userId') ?? 0;
      final result = await CompanySessionManager.callKwWithCompany({
        'model': 'res.users',
        'method': 'has_group',
        'args': major >= 18
            ? [uid, 'stock.group_stock_sign_delivery']
            : ['stock.group_stock_sign_delivery'],
        'kwargs': {},
      });
      return result == true;
    } catch (_) {
      return false;
    }
  }

  /// Stores the recipient's signature on the picking itself.
  ///
  /// `stock.picking.signature` is what Odoo prints on the delivery slip and
  /// reports on; an attachment named `signature.png` is invisible to both.
  /// Writing it also makes Odoo run its own signing flow — `write()` calls
  /// `_attach_sign()`, which renders the signed delivery note and posts it to
  /// the chatter (`stock/models/stock_picking.py`).
  ///
  /// There is no signer-name field to go with it: the picking records who
  /// signed through `partner_id`, which is what Odoo's chatter message uses.
  Future<void> saveSignature(int pickingId, String base64Png) async {
    await CompanySessionManager.callKwWithCompany({
      'model': 'stock.picking',
      'method': 'write',
      'args': [
        [pickingId],
        {'signature': base64Png},
      ],
      'kwargs': {},
    });
  }

  /// Reads back the stored signature as base64, or `null` when unsigned.
  ///
  /// Kept out of [loadPickings] deliberately, so a server that does not define
  /// the field fails only this extra rather than the entire picking load.
  Future<String?> loadSignature(int pickingId) async {
    try {
      final rows = await CompanySessionManager.callKwWithCompany({
        'model': 'stock.picking',
        'method': 'read',
        'args': [
          [pickingId],
          ['signature'],
        ],
        'kwargs': {},
      });
      if (rows is! List || rows.isEmpty) return null;

      return odooBinaryContent(
        (rows.first as Map<String, dynamic>)['signature'],
      );
    } catch (_) {
      return null;
    }
  }
}
