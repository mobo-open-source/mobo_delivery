import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:odoo_rpc/odoo_rpc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../LoginPage/models/session_model.dart';
import '../../../LoginPage/services/auth_service.dart';
import '../../../LoginPage/services/common_storage_service.dart';
import '../../../LoginPage/services/odoo_server_database.dart';
import '../../../LoginPage/services/storage_service.dart';
import '../../security/self_signed.dart';
import '../../session/database_expiry.dart';
import '../../security/secure_storage_service.dart';
import '../services/connectivity_service.dart';
import '../../../shared/utils/server_url_utils.dart';
import '../../../shared/widgets/loaders/loading_widget.dart';
import '../../../NavBars/Pickings/PickingFormPage/services/hive_service.dart';

/// The server no longer accepts the active session: it was logged out in
/// Odoo (Preferences → Security → Devices), the password changed, or
/// `db_name` moved the server to another database.
///
/// This is the *only* condition that signs a user out. A single request
/// seeing a session error is not evidence of anything: the server is asked
/// whether the session still holds ([CompanySessionManager.callWithSession]),
/// and only an answer that it does not ends it. By the time this is thrown
/// the app has already signed out of that account.
class SessionUnrecoverableException implements Exception {
  final String message;

  /// What the user is told.
  static const String userMessage =
      'Your session has expired. Please sign in again.';

  const SessionUnrecoverableException([this.message = userMessage]);

  @override
  String toString() => message;
}

/// Central manager for Odoo session lifecycle and RPC safety handling.
///
/// Handles:
/// - Login & session persistence
/// - Session caching & refresh
/// - Odoo client lifecycle
/// - Company context injection
/// - Safe RPC calls that sign out once the server ends the session
class CompanySessionManager {
  static OdooClient? _client;
  static SessionModel? _cachedSession;

  /// Last successful authentication time.
  static DateTime? _lastAuthTime;

  /// Duration for which cached client/session is considered valid.
  static const Duration _sessionCacheValidDuration = Duration(minutes: 5);

  /// Whether the current company selection has been checked against the
  /// companies this user actually has, during this run.
  ///
  /// The persisted selection cannot be trusted on its own: `companyId` falls
  /// back to a hardcoded `1` when nothing was stored, and
  /// `allowed_company_ids` is only ever written when non-empty, so a list
  /// belonging to a previously signed-in account survives indefinitely.
  /// Sending an unvalidated selection makes Odoo reject *every* request with
  /// "Access to unauthorized or invalid companies."
  ///
  /// So nothing is sent until [updateCompanySelection] reports a selection
  /// that `CompanyProvider` has confirmed against the server. Odoo then
  /// falls back to the user's own companies, which are valid by definition.
  static bool _companyContextValidated = false;

  /// Optional listener for session updates (UI refresh / state sync).
  static Function(SessionModel)? _onSessionUpdated;

  /// Register listener to be notified when session changes.
  static void registerSessionListener(Function(SessionModel) callback) {
    _onSessionUpdated = callback;
  }

  /// Whether Odoo itself said the session is gone. odoo_rpc raises
  /// [OdooSessionExpiredException] for JSON-RPC error code 100 and for nothing
  /// else, so this is the one signal that proves the login is dead.
  static bool _isSessionExpiredError(Object e) {
    if (e is OdooSessionExpiredException) return true;
    final errorStr = e.toString().toLowerCase();
    return errorStr.contains('session expired') ||
        errorStr.contains('invalid session');
  }

  /// Failures a lost session can produce but so can plenty else: an HTML page
  /// where JSON was expected (a proxy or gateway error, a captive portal, a
  /// login redirect, a 404 once `db_name` moved the server to another
  /// database — odoo_rpc decodes the body without looking at the status, so
  /// all of these surface as a [FormatException]), or a 401/403. Each earns
  /// one question to the server; none of them alone is proof the session
  /// died.
  static bool _mightBeSessionLoss(Object e) {
    if (_isInvalidCompanyContext(e)) return false;
    final errorStr = e.toString().toLowerCase();
    return e is FormatException ||
        errorStr.contains('formatexception') ||
        errorStr.contains('unexpected character') ||
        errorStr.contains('<html') ||
        errorStr.contains('<!doctype html') ||
        errorStr.contains('401') ||
        errorStr.contains('unauthorized') ||
        errorStr.contains('access denied') ||
        errorStr.contains('authentication') ||
        errorStr.contains('forbidden') ||
        errorStr.contains('403');
  }

  /// Open add-account / switch-account screens. While any is open, a session
  /// loss reported by a screen still mounted underneath is not acted on: that
  /// flow is about to replace or restore the session itself, and a logout
  /// fired from a page the user has already left would tear it down mid-way.
  static int _accountFlowDepth = 0;

  static void beginAccountFlow() => _accountFlowDepth++;

  static void endAccountFlow() {
    if (_accountFlowDepth > 0) _accountFlowDepth--;
  }

  static bool _isLoggingOut = false;

  /// Where a screen hands a [SessionUnrecoverableException] it caught, instead
  /// of calling [logout] itself. Screens stay mounted under whatever is pushed
  /// on top of them, so a request that started on one can fail after the user
  /// has moved on; this is the single place that decides whether that ends
  /// the session.
  static Future<void> onSessionLost(BuildContext context) async {
    if (_accountFlowDepth > 0) return;
    // Already signed out: the server ended the session, and callWithSession
    // signed out of that account before handing the screen this exception.
    if (!await isSessionValid()) return;
    if (!context.mounted) return;
    await logout(context);
  }

  /// Forces reload of session from SharedPreferences.
  static Future<void> forceRefreshFromPrefs() async {
    _cachedSession = null;
    await getCurrentSession();
  }

  /// Returns cached session or loads from local storage.
  static Future<SessionModel?> getCurrentSession() async {
    if (_cachedSession != null) return _cachedSession;

    final prefs = await SharedPreferences.getInstance();
    final isLoggedIn = prefs.getBool('isLoggedIn') ?? false;
    if (!isLoggedIn) return null;

    final String? sessionId = prefs.getString('sessionId');
    final int? userId = prefs.getInt('userId');
    final String? url = prefs.getString('url');

    if (sessionId == null ||
        sessionId.isEmpty ||
        userId == null ||
        url == null ||
        url.isEmpty) {
      return null;
    }

    /// Convert stored allowed company ids (string list) to int list.
    final List<String> allowedRaw =
        prefs.getStringList('allowed_company_ids') ?? [];
    final List<int> allowedCompanyIds = allowedRaw
        .map((e) => int.tryParse(e) ?? 0)
        .where((e) => e > 0)
        .toList();

    final session = SessionModel(
      sessionId: sessionId,
      userName: prefs.getString('userName'),
      userLogin: prefs.getString('userLogin'),
      userId: userId,
      serverVersion: prefs.getString('serverVersion'),
      userLang: prefs.getString('userLang'),
      partnerId: prefs.getInt('partnerId'),
      userTimezone: prefs.getString('userTimezone'),
      companyId: prefs.getInt('companyId'),
      companyName: prefs.getString('company_name'),
      isSystem: prefs.getBool('isSystem') ?? false,
      isPortal: prefs.getBool('isPortal') ?? false,
      version: prefs.getInt('version'),
      allowedCompanyIds: allowedCompanyIds,
    );

    _cachedSession = session;

    /// Update connectivity monitoring with current server.
    ConnectivityService.instance.setCurrentServerUrl(url);
    return session;
  }

  /// Returns whether login state exists locally.
  static Future<bool> isSessionValid() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool('isLoggedIn') ?? false;
  }

  /// Notifies listeners after session creation/update.
  static Future<void> notifySessionCreated() async {
    await forceRefreshFromPrefs();
    final session = await getCurrentSession();
    if (session != null) {
      _onSessionUpdated?.call(session);
    }
  }

  /// Initializes session from browser session cookie.
  static Future<void> loginFromBrowserSession({
    required String sessionId,
    required String url,
    required String database,
    required Map<String, dynamic> sessionInfo,
  }) async {
    final prefs = await SharedPreferences.getInstance();

    /// Persist session basics.
    await prefs.setBool('isLoggedIn', true);
    await prefs.setString('url', url);
    await prefs.setString('selectedDatabase', database);
    await prefs.setString('database', database);
    await prefs.setString('sessionId', sessionId);

    /// Persist user/session metadata.
    await prefs.setInt('userId', sessionInfo['uid']);
    await prefs.setString('userName', sessionInfo['name']);
    await prefs.setString('userLogin', sessionInfo['login']);
    await prefs.setString(
      'serverVersion',
      sessionInfo['server_version'].toString(),
    );
    await prefs.setString(
      'userLang',
      sessionInfo['user_context']['lang'] ?? 'en_US',
    );
    await prefs.setString(
      'userTimezone',
      sessionInfo['user_context']['tz'] ?? 'UTC',
    );
    await prefs.setInt('partnerId', sessionInfo['partner_id']);
    await prefs.setInt('companyId', sessionInfo['company_id']);
    await prefs.setString('company_name', sessionInfo['company_name']);
    await prefs.setBool('isSystem', sessionInfo['is_system'] ?? false);

    /// Build Odoo session object.
    final odooSession = OdooSession(
      id: sessionId,
      dbName: database,
      userId: sessionInfo['uid'],
      partnerId: sessionInfo['partner_id'],
      userLogin: sessionInfo['login'],
      userName: sessionInfo['name'],
      userLang: sessionInfo['user_context']['lang'] ?? 'en_US',
      userTz: sessionInfo['user_context']['tz'] ?? 'UTC',
      isSystem: sessionInfo['is_system'] ?? false,
      serverVersion: sessionInfo['server_version'].toString(),
      companyId: sessionInfo['company_id'],
      allowedCompanies: [],
    );

    /// Reset old client before creating new one. Dropped, not closed: the
    /// transport behind every OdooClient is the shared `ioClient`, so closing
    /// one would break every other caller.
    _client = OdooClient(url, sessionId: odooSession, httpClient: ioClient);

    /// Cache session locally.
    _cachedSession = SessionModel(
      sessionId: sessionId,
      userId: sessionInfo['uid'],
      userName: sessionInfo['name'],
      userLogin: sessionInfo['login'],
      serverVersion: odooSession.serverVersion,
      userLang: odooSession.userLang,
      partnerId: odooSession.partnerId,
      userTimezone: odooSession.userTz,
      companyId: odooSession.companyId,
      companyName: sessionInfo['company_name'],
      isSystem: odooSession.isSystem,
    );

    _lastAuthTime = DateTime.now();
    _onSessionUpdated?.call(_cachedSession!);
  }

  /// Authenticates user and creates new session.
  static Future<bool> loginAndSaveSession({
    required String serverUrl,
    required String database,
    required String userLogin,
    required String password,
    session_Id,
    bool autoLoadCompanies = true,
  }) async {
    final normalizedUrl = normalizeServerUrl(serverUrl);

    final authService = AuthService();
    final SessionModel? sessionModel = await authService.authenticateOdoo(
      url: normalizedUrl,
      database: database,
      username: userLogin,
      password: password,
      sessionId: session_Id,
    );

    if (sessionModel == null) return false;

    // Checked before anything is persisted, so an expired database never
    // reaches a stored session the rest of the app would trust.
    if (await DatabaseExpiry.isExpired(
      serverUrl: normalizedUrl,
      sessionId: sessionModel.sessionId,
    )) {
      throw const DatabaseExpiredException();
    }

    /// Persist password securely for auto-refresh
    await SecureStorageService().savePassword(
      url: normalizedUrl,
      database: database,
      username: userLogin,
      password: password,
    );

    /// Persist session & login state.
    final storage = StorageService();
    await storage.saveSession(sessionModel);
    await storage.saveLoginState(
      isLoggedIn: true,
      database: database,
      url: normalizedUrl,
    );

    /// Recreate Odoo client using stored values.
    final prefs = await SharedPreferences.getInstance();
    final db =
        prefs.getString('selectedDatabase') ??
        prefs.getString('database') ??
        '';
    final sessionId = prefs.getString('sessionId') ?? '';
    final serverVersion = prefs.getString('serverVersion') ?? '';
    final userLang = prefs.getString('userLang') ?? '';
    final allowedCompaniesStringList =
        prefs.getStringList('allowedCompanies') ?? [];

    final allowedCompanies = allowedCompaniesStringList
        .map((jsonString) => Company.fromJson(jsonDecode(jsonString)))
        .toList();
    final session = OdooSession(
      id: sessionId,
      userId: prefs.getInt('userId') ?? 0,
      partnerId: prefs.getInt('partnerId') ?? 0,
      userLogin: prefs.getString('userLogin') ?? '',
      userName: prefs.getString('userName') ?? '',
      userLang: userLang,
      userTz: '',
      isSystem: prefs.getBool('isSystem') ?? false,
      dbName: db,
      serverVersion: serverVersion,
      companyId: prefs.getInt('companyId') ?? 1,
      allowedCompanies: allowedCompanies,
    );
    // Dropped, not closed: the transport behind every OdooClient is the
    // shared `ioClient`, so closing one would break every other caller.
    _client = null;

    _client = OdooClient(
      normalizedUrl,
      sessionId: session,
      httpClient: ioClient,
    );
    _cachedSession = sessionModel;
    _lastAuthTime = DateTime.now();

    ConnectivityService.instance.setCurrentServerUrl(normalizedUrl);
    _onSessionUpdated?.call(sessionModel);
    await OdooServerDatabase.rememberDatabase(normalizedUrl, database);

    return true;
  }

  /// Clears cached session and client instance.
  static Future<void> clearSessionCache() async {
    _cachedSession = null;
    // Dropped, not closed: the transport behind every OdooClient is the
    // shared `ioClient`, so closing one would break every other caller.
    _client = null;
    _lastAuthTime = null;

    _companyContextValidated = false;
  }

  /// Restores session for selected company context.
  static Future<bool> restoreSession({required int companyId}) async {
    if (companyId <= 0) return false;

    final session = await getCurrentSession();
    if (session == null) return false;

    final url = (await SharedPreferences.getInstance()).getString('url') ?? '';
    if (url.isEmpty) return false;

    try {
      await ConnectivityService.instance.ensureInternetOrThrow();
      await ConnectivityService.instance.ensureServerReachable(url);

      /// Update session with new company selection.
      final updatedSession = SessionModel(
        sessionId: session.sessionId,
        userName: session.userName,
        userLogin: session.userLogin,
        userId: session.userId,
        serverVersion: session.serverVersion,
        userLang: session.userLang,
        partnerId: session.partnerId,
        userTimezone: session.userTimezone,
        companyId: companyId,
        companyName: session.companyName,
        isSystem: session.isSystem,
        version: session.version,
      );

      final prefs = await SharedPreferences.getInstance();
      final db =
          prefs.getString('selectedDatabase') ??
          prefs.getString('database') ??
          '';
      final sessionId = prefs.getString('sessionId') ?? '';
      final serverVersion = prefs.getString('serverVersion') ?? '';
      final userLang = prefs.getString('userLang') ?? '';
      final allowedCompaniesStringList =
          prefs.getStringList('allowedCompanies') ?? [];

      final allowedCompanies = allowedCompaniesStringList
          .map((jsonString) => Company.fromJson(jsonDecode(jsonString)))
          .toList();
      final odooSession = OdooSession(
        id: sessionId,
        userId: prefs.getInt('userId') ?? 0,
        partnerId: prefs.getInt('partnerId') ?? 0,
        userLogin: prefs.getString('userLogin') ?? '',
        userName: prefs.getString('userName') ?? '',
        userLang: userLang,
        userTz: '',
        isSystem: prefs.getBool('isSystem') ?? false,
        dbName: db,
        serverVersion: serverVersion,
        companyId: prefs.getInt('companyId') ?? 1,
        allowedCompanies: allowedCompanies,
      );

      final OdooClient client = OdooClient(
        url,
        sessionId: odooSession,
        httpClient: ioClient,
      );
      await StorageService().saveSession(updatedSession);

      _client = client;
      _cachedSession = updatedSession;
      _lastAuthTime = DateTime.now();
      ConnectivityService.instance.setCurrentServerUrl(url);
      _onSessionUpdated?.call(updatedSession);

      return true;
    } catch (e) {
      return false;
    }
  }

  /// Updates the current session with the selected company and allowed company IDs.
  /// Saves the updated session locally and refreshes cached session data.
  /// Triggers session update listeners after successful save.
  static Future<void> updateCompanySelection({
    required int companyId,
    required List<int> allowedCompanyIds,
  }) async {
    final session = await getCurrentSession();
    if (session == null) return;

    final updated = SessionModel(
      sessionId: session.sessionId,
      userName: session.userName,
      userLogin: session.userLogin,
      userId: session.userId,
      serverVersion: session.serverVersion,
      userLang: session.userLang,
      partnerId: session.partnerId,
      userTimezone: session.userTimezone,
      companyId: companyId,
      companyName: session.companyName,
      isSystem: session.isSystem,
      version: session.version,
    );

    await StorageService().saveSession(updated);
    _cachedSession = updated;

    _companyContextValidated = true;

    _onSessionUpdated?.call(updated);
  }

  /// Fetches the list of companies the current user is allowed to access.
  /// Retrieves company IDs from user data and returns company details.
  /// Returns an empty list if session is invalid or API call fails.
  static Future<List<Map<String, dynamic>>> getAllowedCompaniesList() async {
    final client = await getClientEnsured();
    final session = await getCurrentSession();
    if (session == null || session.userId == null) return [];

    try {
      final result = await client.callKw({
        'model': 'res.users',
        'method': 'read',
        'args': [
          [session.userId],
          ['company_ids'],
        ],
        'kwargs': {},
      });

      if (result is List && result.isNotEmpty) {
        final companyIds =
            (result[0]['company_ids'] as List?)?.cast<int>() ?? [];
        if (companyIds.isEmpty) return [];

        final companies = await client.callKw({
          'model': 'res.company',
          'method': 'search_read',
          'args': [
            [
              ['id', 'in', companyIds],
            ],
          ],
          'kwargs': {
            'fields': ['id', 'name'],
          },
        });

        if (companies is List) {
          return companies.cast<Map<String, dynamic>>();
        }
      }
    } catch (_) {}

    return [];
  }

  /// Retrieves the currently selected company ID from session or local storage.
  /// Falls back to SharedPreferences if session value is unavailable.
  /// Returns null if no company selection is found.
  static Future<int?> getSelectedCompanyId() async {
    final session = await getCurrentSession();
    if (session?.companyId != null) {
      return session!.companyId;
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getInt('selected_company_id');
    } catch (_) {
      return null;
    }
  }

  /// Retrieves allowed company IDs from session or local storage.
  /// Converts stored string values to integer IDs safely.
  /// Returns an empty list if no allowed companies are found.
  static Future<List<int>> getSelectedAllowedCompanyIds() async {
    final session = await getCurrentSession();
    if (session != null && session.allowedCompanyIds.isNotEmpty) {
      return session.allowedCompanyIds;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getStringList('selected_allowed_company_ids') ?? [];
      return raw.map((e) => int.tryParse(e) ?? -1).where((e) => e > 0).toList();
    } catch (_) {
      return [];
    }
  }

  /// Executes an RPC call while injecting company context into the request.
  /// Ensures selected and allowed company IDs are included in the payload.
  /// Uses session or stored values if company data is not explicitly provided.
  static Future<dynamic> callKwWithCompany(
    Map<String, dynamic> payload, {
    int? companyId,
    List<int>? allowedCompanyIds,
  }) async {
    final map = Map<String, dynamic>.from(payload);

    Map<String, dynamic> kwargs = {};
    final rawKwargs = map['kwargs'];
    if (rawKwargs is Map) {
      kwargs = rawKwargs.map((key, value) => MapEntry(key.toString(), value));
    }

    Map<String, dynamic> ctx = {};
    final rawCtx = kwargs['context'];
    if (rawCtx is Map) {
      ctx = rawCtx.map((key, value) => MapEntry(key.toString(), value));
    }
    int? selectedCompany = companyId;
    List<int>? allowed = allowedCompanyIds;

    if (selectedCompany == null || allowed == null) {
      final session = await getCurrentSession();
      selectedCompany ??= session?.companyId ?? await getSelectedCompanyId();
      allowed ??= session?.allowedCompanyIds.isNotEmpty == true
          ? session!.allowedCompanyIds
          : await getSelectedAllowedCompanyIds();
    }

    if (selectedCompany != null && _companyContextValidated) {
      ctx['company_id'] = selectedCompany;

      final rest = {...allowed}..remove(selectedCompany);
      ctx['allowed_company_ids'] = <int>[selectedCompany, ...rest];
    }

    kwargs['context'] = ctx;
    map['kwargs'] = kwargs;

    try {
      return await callWithSession((client) => client.callKw(map));
    } catch (e) {
      if (!_isInvalidCompanyContext(e)) rethrow;

      _companyContextValidated = false;
      _cachedSession = null;
      final retryCtx = Map<String, dynamic>.from(ctx)
        ..remove('company_id')
        ..remove('allowed_company_ids');
      final retryKwargs = Map<String, dynamic>.from(kwargs)
        ..['context'] = retryCtx;
      final retryMap = Map<String, dynamic>.from(map)..['kwargs'] = retryKwargs;

      return await callWithSession((client) => client.callKw(retryMap));
    }
  }

  /// Whether Odoo rejected the request's company context rather than the
  /// request itself — raised by `env.companies` when `allowed_company_ids`
  /// names a company this user cannot access.
  static bool _isInvalidCompanyContext(Object e) {
    return e.toString().toLowerCase().contains(
      'unauthorized or invalid companies',
    );
  }

  /// Initializes app session using browser-stored Odoo session details.
  /// Reads session data from local storage, cleans session ID, and creates Odoo client.
  /// Restores cached session and notifies listeners if initialization succeeds.
  static Future<void> initializeFromBrowserSession() async {
    final prefs = await SharedPreferences.getInstance();

    final String? rawSessionId = prefs.getString('odoo_session_id_raw');
    final String? url = prefs.getString('url');
    final String? database =
        prefs.getString('selectedDatabase') ?? prefs.getString('database');

    if (rawSessionId == null || rawSessionId.isEmpty) {
      return;
    }
    if (url == null || url.isEmpty) {
      return;
    }
    if (database == null || database.isEmpty) {
      return;
    }

    String cleanSessionId = rawSessionId.trim();
    if (cleanSessionId.contains(';')) {
      cleanSessionId = cleanSessionId.split(';').first.trim();
    }
    if (cleanSessionId.contains('=')) {
      cleanSessionId = cleanSessionId.split('=').last.trim();
    }

    final odooSession = OdooSession(
      id: cleanSessionId,
      dbName: database,
      userId: prefs.getInt('userId') ?? 0,
      partnerId: prefs.getInt('partnerId') ?? 0,
      userLogin: prefs.getString('userLogin') ?? '',
      userName: prefs.getString('userName') ?? '',
      userLang: prefs.getString('userLang') ?? 'en_US',
      userTz: prefs.getString('userTimezone') ?? 'UTC',
      isSystem: prefs.getBool('isSystem') ?? false,
      serverVersion: prefs.getString('serverVersion') ?? '',
      companyId: prefs.getInt('companyId') ?? 1,
      allowedCompanies: [],
    );

    // Dropped, not closed: the transport behind every OdooClient is the
    // shared `ioClient`, so closing one would break every other caller.
    _client = null;

    try {
      _client = OdooClient(url, sessionId: odooSession, httpClient: ioClient);

      _cachedSession = SessionModel(
        sessionId: cleanSessionId,
        userId: odooSession.userId,
        userName: odooSession.userName,
        userLogin: odooSession.userLogin,
        serverVersion: odooSession.serverVersion,
        userLang: odooSession.userLang,
        partnerId: odooSession.partnerId,
        userTimezone: odooSession.userTz,
        companyId: odooSession.companyId,
        companyName: prefs.getString('company_name') ?? 'Company',
        isSystem: odooSession.isSystem,
      );

      _lastAuthTime = DateTime.now();

      ConnectivityService.instance.setCurrentServerUrl(url);
      _onSessionUpdated?.call(_cachedSession!);
    } catch (e) {
      _client = null;
      _cachedSession = null;
    }
  }

  /// Ensures valid Odoo client instance exists.
  static Future<OdooClient> getClientEnsured() async {
    final session = await getCurrentSession();
    if (session == null) throw StateError('No session. Login required.');

    final prefs = await SharedPreferences.getInstance();
    final url = prefs.getString('url') ?? '';
    if (prefs.containsKey('odoo_session_id_raw')) {
      await initializeFromBrowserSession();
      if (_client != null) return _client!;
    }

    /// Reuse cached client if still valid.
    if (_client != null &&
        _cachedSession != null &&
        _lastAuthTime != null &&
        DateTime.now().difference(_lastAuthTime!) <
            _sessionCacheValidDuration) {
      return _client!;
    }

    final db =
        prefs.getString('selectedDatabase') ??
        prefs.getString('database') ??
        '';
    final sessionId = prefs.getString('sessionId') ?? '';
    final serverVersion = prefs.getString('serverVersion') ?? '';
    final userLang = prefs.getString('userLang') ?? '';
    final allowedCompaniesStringList =
        prefs.getStringList('allowedCompanies') ?? [];

    final allowedCompanies = allowedCompaniesStringList
        .map((jsonString) => Company.fromJson(jsonDecode(jsonString)))
        .toList();
    final odooSession = OdooSession(
      id: sessionId,
      userId: prefs.getInt('userId') ?? 0,
      partnerId: prefs.getInt('partnerId') ?? 0,
      userLogin: prefs.getString('userLogin') ?? '',
      userName: prefs.getString('userName') ?? '',
      userLang: userLang,
      userTz: '',
      isSystem: prefs.getBool('isSystem') ?? false,
      dbName: db,
      serverVersion: serverVersion,
      companyId: prefs.getInt('companyId') ?? 1,
      allowedCompanies: allowedCompanies,
    );

    final client = OdooClient(
      url,
      sessionId: odooSession,
      httpClient: ioClient,
    );

    _client = client;
    _lastAuthTime = DateTime.now();
    return client;
  }

  /// Detects an exception that looks like it came from a dead/reset
  /// connection rather than a genuinely unreachable server — the kind
  /// `_client`'s cached, pooled keep-alive socket produces once it's gone
  /// stale (e.g. after the app sits backgrounded, or during a dev hot
  /// reload's edit-save gap) while still inside its 5-minute cache window.
  static bool _looksLikeStaleConnection(Object e) {
    final s = e.toString().toLowerCase();
    return s.contains('socketexception') ||
        s.contains('clientexception') ||
        s.contains('connection closed') ||
        s.contains('connection reset') ||
        s.contains('connection refused') ||
        s.contains('failed to connect') ||
        s.contains('connection failed') ||
        s.contains('broken pipe');
  }

  /// Runs [action] with the active session.
  ///
  /// A failure that looks like a dead session is settled by asking the server
  /// ([_sessionStillValid]) rather than by signing in again with the saved
  /// password. A session the user or the server ended (Odoo's Preferences →
  /// Devices → Log out, a password change, `db_name` moving to another
  /// database) has to stay ended, as it does in the browser:
  /// - the session is gone: the app signs out of that account and opens the
  ///   login screen ([onSessionEnded]), and the call throws
  ///   [SessionUnrecoverableException];
  /// - the server cannot be reached: the error is thrown as it is, and the
  ///   user stays signed in;
  /// - the session holds: the call is retried once, and a second failure is
  ///   an ordinary error.
  static Future<T> callWithSession<T>(
    Future<T> Function(OdooClient client) action,
  ) async {
    final client = await getClientEnsured();
    // Read before the call: odoo_rpc clears the client's id itself when Odoo
    // answers that the session expired.
    final sessionId = client.sessionId?.id ?? '';

    try {
      final result = await action(client);
      await _persistRotatedSessionId(client);
      return result;
    } catch (e) {
      if (e is NoInternetException || e is ServerUnreachableException) rethrow;

      if (_isSessionExpiredError(e) || _mightBeSessionLoss(e)) {
        if (sessionId.isEmpty) rethrow;
        if (!await _checkSessionOnce(sessionId)) {
          await _endSession();
          throw const SessionUnrecoverableException();
        }
        if (identical(client, _client) && client.sessionId?.id != sessionId) {
          // Still valid, but the client dropped or replaced its id: build it
          // again from the stored one, which the server just confirmed.
          _client = null;
          _lastAuthTime = null;
        }
        final retry = await getClientEnsured();
        final result = await action(retry);
        await _persistRotatedSessionId(retry);
        return result;
      }
      // The response that failed may still have carried the rotated cookie.
      // Not so for a dead session: its cookie is a new, anonymous one.
      await _persistRotatedSessionId(client);
      if (_looksLikeStaleConnection(e)) {
        _client = null;
        final freshClient = await getClientEnsured();
        return await action(freshClient);
      }
      rethrow;
    }
  }

  /// Called once the server has ended the active session, to sign the user
  /// out of that account and show the login screen. Registered by the app at
  /// start-up.
  static Future<void> Function()? onSessionEnded;

  /// Shared in-flight check, so concurrent failures ask the server once.
  static Future<bool>? _check;

  /// Shared in-flight sign-out, so concurrent failures sign out once.
  static Future<void>? _ending;

  /// Asks the server whether the active session still holds, and signs out
  /// if it does not.
  ///
  /// For moments with no call to fail, such as the app coming back to the
  /// foreground after the user logged the device out in Odoo. An unreachable
  /// server, or no one signed in, changes nothing.
  static Future<void> verifySession() async {
    try {
      if (await getCurrentSession() == null) return;
      final sessionId = await liveSessionId();
      if (sessionId.isEmpty) return;
      if (!await _checkSessionOnce(sessionId)) await _endSession();
    } catch (_) {
      // Unreachable is not ended; the next call will tell.
    }
  }

  static Future<bool> _checkSessionOnce(String sessionId) => _check ??=
      _sessionStillValid(sessionId).whenComplete(() => _check = null);

  /// Whether [sessionId] is still the signed-in user's session.
  static Future<bool> _sessionStillValid(String sessionId) async {
    final prefs = await SharedPreferences.getInstance();
    return isServerSessionAlive(
      url: prefs.getString('url') ?? '',
      database:
          prefs.getString('selectedDatabase') ??
          prefs.getString('database') ??
          '',
      sessionId: sessionId,
      userId: (await getCurrentSession())?.userId,
    );
  }

  /// Asks Odoo at [url] who [sessionId] belongs to: true only when it is
  /// still [userId]'s live session.
  ///
  /// Throws when the server cannot be reached; any answer that is not the
  /// user's live session (Odoo's session-expired fault, another uid, an HTML
  /// or 404 page) means the session is gone.
  static Future<bool> isServerSessionAlive({
    required String url,
    required String database,
    required String sessionId,
    required int? userId,
  }) async {
    if (url.isEmpty || sessionId.isEmpty) return false;
    // Dropped, not closed: the transport behind every OdooClient is the
    // shared `ioClient`, so closing one would break every other caller.
    final client = OdooClient(
      url,
      sessionId: _bareSession(sessionId, database),
      httpClient: ioClient,
    );
    try {
      final info = await client.callRPC(
        '/web/session/get_session_info',
        'call',
        <String, dynamic>{},
      );
      final uid = info is Map ? info['uid'] : null;
      return uid is int && uid > 0 && uid == userId;
    } on OdooException {
      return false;
    } on FormatException {
      return false;
    }
  }

  /// An [OdooSession] carrying only what a request needs: its id.
  static OdooSession _bareSession(String sessionId, String database) =>
      OdooSession(
        id: sessionId,
        userId: 0,
        partnerId: 0,
        userLogin: '',
        userName: '',
        userLang: '',
        userTz: '',
        isSystem: false,
        dbName: database,
        serverVersion: '',
        companyId: 0,
        allowedCompanies: const [],
      );

  /// Signs out once for every call that found the session ended. Not while
  /// an add-account or switch-account flow is open (see [beginAccountFlow]):
  /// that flow replaces or restores the session itself.
  static Future<void> _endSession() {
    if (_accountFlowDepth > 0) return Future.value();
    return _ending ??= Future(() async {
      await onSessionEnded?.call();
    }).whenComplete(() => _ending = null);
  }

  /// Ends [sessionId] on the server at [url]. Best effort: the local sign-out
  /// is what signs the user out, so this never throws.
  static Future<void> endServerSession({
    required String url,
    required String database,
    required String sessionId,
  }) async {
    if (url.isEmpty || sessionId.isEmpty) return;
    // Dropped, not closed: the transport behind every OdooClient is the
    // shared `ioClient`, so closing one would break every other caller.
    final client = OdooClient(
      url,
      sessionId: _bareSession(sessionId, database),
      httpClient: ioClient,
    );
    try {
      await client.destroySession().timeout(const Duration(seconds: 10));
    } catch (_) {}
  }

  /// The id the server accepts for the active session now: the live
  /// client's when it belongs to the stored account, else the stored one.
  static Future<String> liveSessionId() async {
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString('sessionId') ?? '';
    final client = _client;
    final live = client?.sessionId;
    if (client != null &&
        live != null &&
        live.id.isNotEmpty &&
        client.baseURL == _origin(prefs.getString('url') ?? '') &&
        live.userId == prefs.getInt('userId')) {
      return live.id;
    }
    return stored;
  }

  /// `scheme://host:port` of [url], as an [OdooClient] keeps it, or '' when
  /// it is not an http(s) address.
  static String _origin(String url) {
    try {
      return Uri.parse(url).origin;
    } catch (_) {
      return '';
    }
  }

  /// Stores the session id the server rotated to, so the next client built,
  /// the next switch back to this account and the next logout use it rather
  /// than the one Odoo deletes two minutes after rotating (Odoo 19+ rotates
  /// every few hours).
  static Future<void> _persistRotatedSessionId(OdooClient client) async {
    try {
      final liveId = client.sessionId?.id ?? '';
      if (liveId.isEmpty || !identical(client, _client)) return;

      final prefs = await SharedPreferences.getInstance();
      final storedId = prefs.getString('sessionId') ?? '';
      if (storedId.isEmpty || storedId == liveId) return;

      await prefs.setString('sessionId', liveId);
      await CommonStorageService().updateAccountSessionId(
        url: prefs.getString('url') ?? '',
        database:
            prefs.getString('selectedDatabase') ??
            prefs.getString('database') ??
            '',
        userLogin: prefs.getString('userLogin') ?? '',
        sessionId: liveId,
      );

      final cached = _cachedSession;
      if (cached != null && cached.sessionId == storedId) {
        _cachedSession = SessionModel(
          sessionId: liveId,
          userName: cached.userName,
          userLogin: cached.userLogin,
          userId: cached.userId,
          serverVersion: cached.serverVersion,
          userLang: cached.userLang,
          partnerId: cached.partnerId,
          userTimezone: cached.userTimezone,
          companyId: cached.companyId,
          companyName: cached.companyName,
          isSystem: cached.isSystem,
          isPortal: cached.isPortal,
          version: cached.version,
          allowedCompanyIds: cached.allowedCompanyIds,
        );
      }
    } catch (_) {}
  }

  /// Safe wrapper for callKw with company context injection.
  static Future<dynamic> safeCallKw(Map<String, dynamic> payload) {
    return callKwWithCompany(payload);
  }

  /// Safe wrapper for callKw without company context.
  static Future<dynamic> safeCallKwWithoutCompany(
    Map<String, dynamic> payload,
  ) {
    return callWithSession((client) => client.callKw(payload));
  }

  /// Clears session data and navigates to the login screen.
  ///
  /// A second call while one is in progress is ignored, so two screens hitting
  /// the same dead session cannot stack two dialogs.
  static Future<void> logout(BuildContext context) async {
    if (_isLoggingOut) return;
    _isLoggingOut = true;
    try {
      await _logout(context);
    } finally {
      _isLoggingOut = false;
    }
  }

  static Future<void> _logout(BuildContext context) async {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        final isDark = Theme.of(context).brightness == Brightness.dark;
        return PopScope(
          canPop: false,
          child: Dialog(
            backgroundColor: isDark ? Colors.grey[900] : Colors.white,
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
            elevation: 8,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    decoration: BoxDecoration(
                      color: Theme.of(
                        context,
                      ).colorScheme.primary.withOpacity(0.08),
                      shape: BoxShape.circle,
                    ),
                    padding: const EdgeInsets.all(16),
                    child: LoadingWidget(
                      color: isDark
                          ? Colors.white
                          : Theme.of(context).colorScheme.primary,
                      size: 50,
                      variant: LoadingVariant.fourRotatingDots,
                    ),
                  ),
                  const SizedBox(height: 24),
                  Text(
                    'Logging out...',
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                      color: isDark ? Colors.white : Colors.black87,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Please wait while we process your request.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 14,
                      color: isDark ? Colors.grey[300] : Colors.grey[700],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );

    await Future.delayed(const Duration(milliseconds: 500));

    // Read before the data goes: every session this logout forgets is ended
    // on the server too, the active one under the id Odoo last rotated it to.
    // Otherwise each stays live in Odoo's Devices list with nothing left on
    // the device to use or end it.
    final ending = await _sessionsToEnd();

    await clearSessionData();

    // Fired and not awaited: a slow or unreachable server must not hold up
    // the logout itself.
    for (final session in ending) {
      unawaited(
        endServerSession(
          url: session['url']!,
          database: session['database']!,
          sessionId: session['sessionId']!,
        ),
      );
    }

    await Future.delayed(const Duration(milliseconds: 100));

    if (context.mounted) {
      Navigator.of(context).pop();
      Navigator.of(context).pushNamedAndRemoveUntil('/login', (route) => false);
    }
  }

  /// Drops everything the signed-in session left on the device: the in-memory
  /// caches, every Hive box, and all preferences bar the two that outlive a
  /// session — the server list and whether onboarding was seen.
  ///
  /// App Lock is deliberately not among them. It is a property of the account
  /// that turned it on, so carrying it past a sign-out hands the next person to
  /// sign in a lock they never chose, over someone else's decision.
  ///
  /// Shared by [logout] and by the sign-in paths that have to undo a session
  /// they already saved, so a rejected sign-in leaves as little behind as a
  /// deliberate one.
  static Future<void> clearSessionData() async {
    await clearSessionCache();
    try {
      final hiveService = HiveService();
      await hiveService.initialize();
      await hiveService.clearAllData();
    } catch (_) {}

    final prefs = await SharedPreferences.getInstance();
    final urlHistory = prefs.getStringList('urlHistory') ?? [];
    final isGetStarted = prefs.getBool('hasSeenGetStarted') ?? false;

    await OdooServerDatabase.clearPreferencesKeepingDatabases(prefs);

    await prefs.setStringList('urlHistory', urlHistory);
    await prefs.setBool('hasSeenGetStarted', isGetStarted);
    await prefs.setBool('isLoggedIn', false);
  }

  /// The active session, under its live id, and every saved account's.
  static Future<List<Map<String, String>>> _sessionsToEnd() async {
    final prefs = await SharedPreferences.getInstance();
    final url = prefs.getString('url') ?? '';
    final database =
        prefs.getString('selectedDatabase') ??
        prefs.getString('database') ??
        '';
    final userLogin = prefs.getString('userLogin') ?? '';
    final ending = <Map<String, String>>[
      {'url': url, 'database': database, 'sessionId': await liveSessionId()},
    ];
    for (final account in await CommonStorageService().getAccounts()) {
      if (_isAccount(account, url, database, userLogin)) continue;
      ending.add({
        'url': (account['url'] ?? '').toString(),
        'database': (account['database'] ?? '').toString(),
        'sessionId': (account['sessionId'] ?? '').toString(),
      });
    }
    return ending;
  }

  static bool _isAccount(
    Map<String, dynamic> account,
    String url,
    String database,
    String userLogin,
  ) =>
      account['userLogin'] == userLogin &&
      normalizeServerUrl(account['url']?.toString()) ==
          normalizeServerUrl(url) &&
      account['database'] == database;

  /// Signs out of the active account only, once the server has ended its
  /// session: the same as [clearSessionData], except that the other saved
  /// accounts stay. The ended account's saved password goes with it, so
  /// nothing is left to sign it in again without the user.
  static Future<void> clearEndedSessionData() async {
    final prefs = await SharedPreferences.getInstance();
    final url = prefs.getString('url') ?? '';
    final database =
        prefs.getString('selectedDatabase') ??
        prefs.getString('database') ??
        '';
    final userLogin = prefs.getString('userLogin') ?? '';
    final others = [
      for (final account in await CommonStorageService().getAccounts())
        if (!_isAccount(account, url, database, userLogin)) account,
    ];

    await clearSessionData();

    if (others.isNotEmpty) {
      await prefs.setString('loggedInAccounts', jsonEncode(others));
    }
    try {
      await SecureStorageService().deletePassword(
        url: url,
        database: database,
        username: userLogin,
      );
    } catch (_) {}
  }
}
