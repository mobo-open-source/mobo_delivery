import 'dart:convert';
import 'package:odoo_rpc/odoo_rpc.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../LoginPage/models/session_model.dart';
import '../../LoginPage/services/odoo_server_database.dart';
import '../../core/company/session/renewed_session_ids.dart';
import '../../shared/utils/server_url_utils.dart';
import '../../NavBars/Pickings/PickingFormPage/services/hive_service.dart';

/// Central storage service for dashboard/session-related persistent data.
///
/// Uses **SharedPreferences** for lightweight key-value storage and delegates
/// Hive operations to [HiveService] for larger/complex data (e.g. offline pickings).
///
/// Key responsibilities:
///   • Save/load Odoo session data after successful login
///   • Manage login state (isLoggedIn, url, database, password)
///   • Store/retrieve user profile cache
///   • Handle multi-account support (saveAccount/getAccounts)
///   • Store map token
///   • Parse allowed companies
///   • Full data clear (logout / reset) while preserving some onboarding flags
class DashboardStorageService {
  final HiveService _hiveService = HiveService();

  /// Saves essential session data after successful Odoo authentication.
  ///
  /// Stores user info, session ID, server version, language, company, etc.
  Future<void> saveSession(SessionModel session) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('userName', session.userName ?? '');
    await prefs.setString('userLogin', session.userLogin ?? '');
    await prefs.setInt('userId', session.userId ?? 0);
    await prefs.setString(
      'sessionId',
      RenewedSessionIds.latest(session.sessionId),
    );
    await prefs.setString('serverVersion', session.serverVersion ?? '');
    await prefs.setString('userLang', session.userLang ?? '');
    await prefs.setInt('partnerId', session.partnerId ?? 0);
    await prefs.setString('userTimezone', session.userTimezone ?? '');
    if (session.companyId != null) {
      await prefs.setInt('companyId', session.companyId!);
    } else {
      await prefs.remove('companyId');
    }
    await prefs.setString('company_name', session.companyName ?? '');
    await prefs.setBool('isSystem', session.isSystem);
    await prefs.setInt('version', session.version ?? 0);

    await prefs.setStringList(
      'allowed_company_ids',
      session.allowedCompanyIds.map((id) => id.toString()).toList(),
    );
  }

  /// Saves login state flags and credentials (used for auto-login / remember me).
  Future<void> saveLoginState({
    required bool isLoggedIn,
    required String database,
    required String url,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('isLoggedIn', isLoggedIn);
    await prefs.setString('selectedDatabase', database);
    await prefs.setString('url', url);
  }

  /// Retrieves all session-related data as a map.
  ///
  /// Used throughout the app (DashboardBloc, ProfileBloc, etc.) to reconstruct
  /// OdooSession or check login state.
  Future<Map<String, dynamic>> getSessionData() async {
    final prefs = await SharedPreferences.getInstance();
    return {
      'userId': prefs.getInt('userId') ?? 0,
      'url': prefs.getString('url') ?? '',
      'db': prefs.getString('selectedDatabase') ?? '',
      'sessionId': prefs.getString('sessionId') ?? '',
      'serverVersion': prefs.getString('serverVersion') ?? '',
      'userLang': prefs.getString('userLang') ?? '',
      'companyId': prefs.getInt('companyId') ?? 1,
      'isSystem': prefs.getBool('isSystem') ?? false,
      'partnerId': prefs.getInt('partnerId') ?? 0,
      'userLogin': prefs.getString('userLogin') ?? '',
      'userName': prefs.getString('userName') ?? '',
      'allowedCompanies': prefs.getStringList('allowedCompanies') ?? [],
      'mapToken':
          await const FlutterSecureStorage().read(key: 'mapToken') ?? '',
    };
  }

  /// Clears **all** SharedPreferences keys (full session/logout).
  ///
  /// Does **not** preserve onboarding flags — use [clearAllData] for that.
  Future<void> clearSession() async {
    final prefs = await SharedPreferences.getInstance();
    await OdooServerDatabase.clearPreferencesKeepingDatabases(prefs);
    await const FlutterSecureStorage().delete(key: 'mapToken');
  }

  /// Saves the encrypted map token (Google Maps / Mapbox / etc.).
  Future<void> saveMapToken(String token) async {
    const storage = FlutterSecureStorage();
    await storage.write(key: 'mapToken', value: token);
  }

  /// Parses JSON-encoded company list into [Company] objects.
  ///
  /// Used when restoring allowed companies from session data.
  List<Company> parseCompanies(List<String> companies) {
    return companies
        .map((jsonString) => Company.fromJson(jsonDecode(jsonString)))
        .toList();
  }

  /// Saves the latest user profile map (from Odoo) as JSON.
  Future<void> saveUserProfile(Map<String, dynamic> user) async {
    final prefs = await SharedPreferences.getInstance();
    prefs.setString(await _userProfileKey(prefs), jsonEncode(user));
  }

  /// Retrieves the last cached user profile (offline fallback).
  Future<Map<String, dynamic>?> getSavedUserProfile() async {
    final prefs = await SharedPreferences.getInstance();
    final data = prefs.getString(await _userProfileKey(prefs));
    if (data != null) {
      return Map<String, dynamic>.from(jsonDecode(data));
    }
    return null;
  }

  /// Cache key for the profile, scoped to the database and user it belongs to.
  ///
  /// A single shared key hands whoever signs in next the previous account's
  /// name and photo until their own profile loads. Falls back to the shared
  /// key when the account isn't identifiable yet, so an early read still finds
  /// anything written under it.
  Future<String> _userProfileKey(SharedPreferences prefs) async {
    final db = (prefs.getString('selectedDatabase') ?? '').replaceAll(
      RegExp(r'[^A-Za-z0-9]'),
      '',
    );
    final uid = prefs.getInt('userId');
    if (db.isEmpty || uid == null || uid == 0) return 'user_profile';
    return 'user_profile_${db}_$uid';
  }

  static const _accountsKey = 'loggedInAccounts';

  /// Identity key for a stored account, used for both upsert and removal.
  bool _isSameAccount(Map<String, dynamic> a, Map<String, dynamic> b) {
    return a['userLogin'] == b['userLogin'] &&
        normalizeServerUrl(a['url']?.toString()) ==
            normalizeServerUrl(b['url']?.toString()) &&
        a['database'] == b['database'];
  }

  /// Saves or updates an account entry (used for account switcher).
  Future<void> saveAccount(Map<String, dynamic> account) async {
    final prefs = await SharedPreferences.getInstance();
    final accounts = await getAccounts();

    account['url'] = normalizeServerUrl(account['url']?.toString());
    account['sessionId'] = RenewedSessionIds.latest(
      (account['sessionId'] ?? '').toString(),
    );
    accounts.removeWhere((a) => _isSameAccount(a, account));

    if (!account.containsKey('image')) {
      account['image'] = '';
    }

    accounts.add(account);

    await prefs.setString(_accountsKey, jsonEncode(accounts));
  }

  /// Updates the cached avatar of one stored account, leaving the rest of the
  /// entry alone. Returns whether a matching account was found.
  ///
  /// The account switcher paints each row from this cached `image`, so a
  /// picture changed on the server is not visible there until it is written
  /// here. Writing it at the moment the picture is saved — rather than
  /// waiting for the dashboard's next profile refresh — is what makes the
  /// new avatar show on the account the user just left.
  ///
  /// Both URLs are normalised before comparing. `saveAccount` normalises the
  /// URL it stores while the session keeps whatever the user typed, so
  /// comparing them raw misses the account on any server entered without a
  /// scheme or with a trailing slash.
  Future<bool> updateAccountImage({
    required dynamic userId,
    required String? url,
    required String? database,
    required String? image,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final accounts = await getAccounts();
    final target = normalizeServerUrl(url);

    var updated = false;
    for (final account in accounts) {
      final sameUser =
          account['userId']?.toString() == userId?.toString();
      final sameServer =
          normalizeServerUrl(account['url']?.toString()) == target;
      final sameDb = account['database'] == database;
      if (sameUser && sameServer && sameDb) {
        account['image'] = image ?? '';
        updated = true;
      }
    }

    if (updated) {
      await prefs.setString(_accountsKey, jsonEncode(accounts));
    }
    return updated;
  }

  /// Retrieves list of saved accounts for quick switching.
  Future<List<Map<String, dynamic>>> getAccounts() async {
    final prefs = await SharedPreferences.getInstance();
    final accountsJson = prefs.getString(_accountsKey);
    if (accountsJson == null) return [];
    final decoded = jsonDecode(accountsJson) as List<dynamic>;
    return decoded.cast<Map<String, dynamic>>();
  }

  /// Clears **all** app data (SharedPreferences + Hive) while preserving:
  ///   • URL history
  ///   • hasSeenGetStarted flag
  ///
  /// Used for full logout, account switch with data reset, or app reset.
  Future<void> clearAllData() async {
    final prefs = await SharedPreferences.getInstance();
    List<String> urlHistory = prefs.getStringList('urlHistory') ?? [];
    bool hasSeenGetStarted = prefs.getBool('hasSeenGetStarted') ?? false;

    await OdooServerDatabase.clearPreferencesKeepingDatabases(prefs);
    await prefs.setStringList('urlHistory', urlHistory);
    await prefs.setBool('hasSeenGetStarted', hasSeenGetStarted);

    await const FlutterSecureStorage().delete(key: 'mapToken');
    await _hiveService.clearAllData();
  }

  Future<void> removeAccount({
    required String userLogin,
    required String userName,
    required int userId,
    required String url,
    required String database,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final accounts = await getAccounts();

    accounts.removeWhere(
      (a) => _isSameAccount(a, {
        'userLogin': userLogin,
        'url': url,
        'database': database,
      }),
    );

    await prefs.setString(_accountsKey, jsonEncode(accounts));
  }
}
