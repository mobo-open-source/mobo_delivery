import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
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
import 'renewed_session_ids.dart';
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

/// The account an answer belongs to. The user id alone is not enough: the
/// administrator is user 2 on nearly every server.
typedef AccountInUse = ({int? userId, String url, String database});

/// A sign-in to go back to (see [CompanySessionManager.currentSignIn]).
typedef SignIn = ({SessionModel session, String url, String database});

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
  /// all of these surface as a [FormatException]), a 401/403, or Odoo's own
  /// "not found". Each earns one question to the server; none of them alone
  /// is proof the session died.
  static bool _mightBeSessionLoss(Object e) {
    if (_isInvalidCompanyContext(e)) return false;
    final errorStr = e.toString().toLowerCase();
    return e is FormatException ||
        _isNotFound(e) ||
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

  /// Whether [e] is Odoo's JSON "404 Not Found" (`werkzeug.exceptions.NotFound`).
  /// Once `db_name` moves the server to another database, the old session
  /// names no database, so Odoo finds no route for the call and answers 404
  /// instead of "session expired". A genuine 404 passes the session check
  /// and is thrown as before.
  static bool _isNotFound(Object e) {
    if (e is! OdooException) return false;
    final text = e.toString();
    return text.contains('werkzeug.exceptions.NotFound') ||
        text.contains('404 Not Found');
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
    if (await getCurrentSession() != null) {
      // The user has switched accounts or signed in again since. The session
      // in use now is another one, so Odoo is asked about that one.
      await verifySession();
      return;
    }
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

  /// [value] when it is a text. Odoo sends `false` for an empty field, such as
  /// the timezone of a user who has none, and `??` lets that through.
  static String _textOr(Object? value, String fallback) =>
      value is String ? value : fallback;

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
      _textOr(sessionInfo['user_context']['lang'], 'en_US'),
    );
    await prefs.setString(
      'userTimezone',
      _textOr(sessionInfo['user_context']['tz'], 'UTC'),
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
      userLang: _textOr(sessionInfo['user_context']['lang'], 'en_US'),
      userTz: _textOr(sessionInfo['user_context']['tz'], 'UTC'),
      isSystem: sessionInfo['is_system'] ?? false,
      serverVersion: sessionInfo['server_version'].toString(),
      companyId: sessionInfo['company_id'],
      allowedCompanies: [],
    );

    /// Reset old client before creating new one. Dropped, not closed: the
    /// transport behind every OdooClient is the shared `ioClient`, so closing
    /// one would break every other caller.
    _client = _newClient(url, odooSession);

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
  ///
  /// [timeout] limits what the server has to answer. Saving starts only after
  /// that, so a sign-in the caller was told has failed can't still replace the
  /// session a moment later, as it could with a timeout around this method.
  static Future<bool> loginAndSaveSession({
    required String serverUrl,
    required String database,
    required String userLogin,
    required String password,
    session_Id,
    bool autoLoadCompanies = true,
    Duration? timeout,
  }) async {
    final normalizedUrl = normalizeServerUrl(serverUrl);

    Future<SessionModel?> signIn() async {
      final session = await AuthService().authenticateOdoo(
        url: normalizedUrl,
        database: database,
        username: userLogin,
        password: password,
        sessionId: session_Id,
      );
      if (session == null) return null;

      // Checked before anything is persisted, so an expired database never
      // reaches a stored session the rest of the app would trust.
      if (await DatabaseExpiry.isExpired(
        serverUrl: normalizedUrl,
        sessionId: session.sessionId,
      )) {
        throw const DatabaseExpiredException();
      }
      return session;
    }

    final sessionModel = await (timeout == null
        ? signIn()
        : signIn().timeout(timeout));
    if (sessionModel == null) return false;

    /// Persist password securely for auto-refresh
    await SecureStorageService().savePassword(
      url: normalizedUrl,
      database: database,
      username: userLogin,
      password: password,
    );

    // Before the new session is stored: a call that ends on the old client
    // meanwhile must not put its id there. The companies selected in the last
    // account are not valid for this one either.
    await clearSessionCache();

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
    // Dropped, not closed: the transport behind every OdooClient is the
    // shared `ioClient`, so closing one would break every other caller.
    _client = _newClient(normalizedUrl, _storedOdooSession(prefs));
    _cachedSession = sessionModel;
    _lastAuthTime = DateTime.now();

    ConnectivityService.instance.setCurrentServerUrl(normalizedUrl);
    _onSessionUpdated?.call(sessionModel);
    await OdooServerDatabase.rememberDatabase(normalizedUrl, database);

    return true;
  }

  /// The sign-in in use now, or null when no one is signed in. Read before an
  /// account is added, for [restoreSignIn] should that account be turned away.
  static Future<SignIn?> currentSignIn() async {
    final session = await getCurrentSession();
    if (session == null) return null;
    final prefs = await SharedPreferences.getInstance();
    return (
      session: session,
      url: prefs.getString('url') ?? '',
      database: _storedDatabase(prefs),
    );
  }

  /// Makes [previous] the sign-in in use again, after an account that may not
  /// use the app has signed in. Its password is forgotten, unless it belongs
  /// to an account that is saved on this device.
  static Future<void> restoreSignIn(SignIn previous) async {
    final prefs = await SharedPreferences.getInstance();
    final url = prefs.getString('url') ?? '';
    final database = _storedDatabase(prefs);
    final userLogin = prefs.getString('userLogin') ?? '';
    // First, so a call that ends on the other account's client can't store
    // its id in this session.
    await clearSessionCache();
    final storage = StorageService();
    await storage.saveSession(previous.session);
    await storage.saveLoginState(
      isLoggedIn: true,
      database: previous.database,
      url: previous.url,
    );
    await clearSessionCache();
    await getCurrentSession();

    final kept = [
      {
        'url': previous.url,
        'database': previous.database,
        'userLogin': previous.session.userLogin,
      },
      ...await CommonStorageService().getAccounts(),
    ];
    if (kept.any((a) => _isAccount(a, url, database, userLogin))) return;
    try {
      await SecureStorageService().deletePassword(
        url: url,
        database: database,
        username: userLogin,
      );
    } catch (_) {}
  }

  /// The database of the signed-in account.
  static String _storedDatabase(SharedPreferences prefs) =>
      prefs.getString('selectedDatabase') ?? prefs.getString('database') ?? '';

  /// The stored session, as `odoo_rpc` takes it.
  static OdooSession _storedOdooSession(SharedPreferences prefs) {
    final companies = prefs.getStringList('allowedCompanies') ?? [];
    return OdooSession(
      id: prefs.getString('sessionId') ?? '',
      userId: prefs.getInt('userId') ?? 0,
      partnerId: prefs.getInt('partnerId') ?? 0,
      userLogin: prefs.getString('userLogin') ?? '',
      userName: prefs.getString('userName') ?? '',
      userLang: prefs.getString('userLang') ?? '',
      userTz: '',
      isSystem: prefs.getBool('isSystem') ?? false,
      dbName: _storedDatabase(prefs),
      serverVersion: prefs.getString('serverVersion') ?? '',
      companyId: prefs.getInt('companyId') ?? 1,
      allowedCompanies: [
        for (final company in companies) Company.fromJson(jsonDecode(company)),
      ],
    );
  }

  /// A client for [url] on [session] that stores every id Odoo renews the
  /// session to.
  static OdooClient _newClient(String url, OdooSession session) {
    final client = OdooClient(
      url,
      sessionId: session,
      httpClient: odooRpcClient,
    );
    _followRotation(client, session.id);
    return client;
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

    final account = await accountInUse();
    if (account == null || account.url.isEmpty) return false;

    try {
      await ConnectivityService.instance.ensureInternetOrThrow();
      await ConnectivityService.instance.ensureServerReachable(account.url);
      // The user may have signed out or switched while the server was asked.
      if (await accountInUse() != account) return false;

      await updateCompanySelection(
        companyId: companyId,
        allowedCompanyIds: const [],
      );
      // Built again from the stored session by the next call.
      _client = null;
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
    if (await getCurrentSession() == null) return;
    // Only the company: the rest of the stored session, its id above all, may
    // have changed since it was read.
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('companyId', companyId);
    final session = _cachedSession;
    if (session == null) return;

    final updated = session.copyWith(
      companyId: companyId,
      allowedCompanyIds: const [],
    );
    _cachedSession = updated;

    _companyContextValidated = true;

    _onSessionUpdated?.call(updated);
  }

  /// Fetches the list of companies the current user is allowed to access.
  /// Retrieves company IDs from user data and returns company details.
  /// Returns an empty list if session is invalid or API call fails.
  static Future<List<Map<String, dynamic>>> getAllowedCompaniesList() async {
    final session = await getCurrentSession();
    if (session == null || session.userId == null) return [];

    try {
      final result = await safeCallKwWithoutCompany({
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

        final companies = await safeCallKwWithoutCompany({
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

    final account = await accountInUse();
    try {
      return await callWithSession((client) => client.callKw(map));
    } catch (e) {
      if (!_isInvalidCompanyContext(e)) rethrow;
      // Not a call to send again on the account the user switched to.
      if (await switchedSince(account)) rethrow;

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

  /// Ensures valid Odoo client instance exists.
  static Future<OdooClient> getClientEnsured() async {
    if (await getCurrentSession() == null) {
      throw StateError('No session. Login required.');
    }
    // Nothing is waited for from here on, so the client can't be built from
    // an account that is being signed out or switched away from.
    final prefs = await SharedPreferences.getInstance();
    final account = _accountInUse(prefs);
    if (account == null) throw StateError('No session. Login required.');

    /// Reuse cached client if still valid, and only for the account it was
    /// built for: one left over from the previous account would go on
    /// answering for the new one.
    final kept = _client;
    if (kept != null &&
        _accountOf(kept) == account &&
        _lastAuthTime != null &&
        DateTime.now().difference(_lastAuthTime!) <
            _sessionCacheValidDuration) {
      return kept;
    }

    final client = _newClient(
      prefs.getString('url') ?? '',
      _storedOdooSession(prefs),
    );
    _client = client;
    _lastAuthTime = DateTime.now();
    return client;
  }

  /// The account in use, or null when no one is signed in.
  static Future<AccountInUse?> accountInUse() async =>
      _accountInUse(await SharedPreferences.getInstance());

  static AccountInUse? _accountInUse(SharedPreferences prefs) =>
      prefs.getBool('isLoggedIn') != true
      ? null
      : (
          userId: prefs.getInt('userId'),
          url: _origin(prefs.getString('url') ?? ''),
          database: _storedDatabase(prefs),
        );

  /// The account [client] signs its calls with. Matches none once `odoo_rpc`
  /// has emptied the client's session.
  static AccountInUse _accountOf(OdooClient client) => (
    userId: client.sessionId?.userId,
    url: client.baseURL,
    database: client.sessionId?.dbName ?? '',
  );

  /// Whether the user has switched accounts since [before] was the one in use.
  /// An answer about that account then says nothing about the one in use now.
  static Future<bool> switchedSince(AccountInUse? before) async {
    final now = await accountInUse();
    return before != null && now != null && now != before;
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
  /// - the server cannot tell: the call throws [ServerUnreachableException],
  ///   and the user stays signed in;
  /// - the session holds: the call is retried once, and a second failure is
  ///   an ordinary error.
  static Future<T> callWithSession<T>(
    Future<T> Function(OdooClient client) action,
  ) async {
    final client = await getClientEnsured();
    // Both read before the call: odoo_rpc clears the client's session itself
    // when Odoo answers that it expired.
    final account = _accountOf(client);
    final sessionId = client.sessionId?.id ?? '';

    try {
      final result = await action(client);
      await _persistRotatedSessionId(client);
      return result;
    } catch (e) {
      if (e is NoInternetException || e is ServerUnreachableException) rethrow;

      final sessionMayBeLost =
          _isSessionExpiredError(e) || _mightBeSessionLoss(e);
      // The response that failed may still have carried the rotated cookie.
      // Not so for a dead session: its cookie is a new, anonymous one.
      if (!sessionMayBeLost) await _persistRotatedSessionId(client);

      // The user has switched accounts while the call ran: its answer says
      // nothing about the session in use now, and the call is not one to
      // repeat on the new account.
      if (await switchedSince(account)) rethrow;

      if (!sessionMayBeLost) {
        if (!_looksLikeStaleConnection(e)) rethrow;
        _client = null;
        final freshClient = await getClientEnsured();
        if (_accountOf(freshClient) != account) rethrow;
        return await action(freshClient);
      }

      // A client built without a session says nothing about the user's.
      if (sessionId.isEmpty) rethrow;

      if ((client.sessionId?.id ?? '').isEmpty && identical(client, _client)) {
        // The client dropped its id. Whatever the check below finds, even
        // nothing, the next call needs one built from the stored id.
        _client = null;
        _lastAuthTime = null;
      }

      // About the id in use now: Odoo may have replaced the one this call
      // started with, or the user has signed in again since.
      if (!await _checkSessionOnce(await liveSessionId())) {
        await _endSession(account);
        throw const SessionUnrecoverableException();
      }
      final retry = await getClientEnsured();
      if (_accountOf(retry) != account) rethrow;
      final result = await action(retry);
      await _persistRotatedSessionId(retry);
      return result;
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

  /// Completes once no sign-out is running any more. A sign-in that starts
  /// before that would be cleared along with the account being signed out.
  static Future<void> signOutFinished() async => await _ending;

  /// Asks the server whether the active session still holds, and signs out
  /// if it does not.
  ///
  /// For moments with no call to fail, such as the app coming back to the
  /// foreground after the user logged the device out in Odoo. An unreachable
  /// server, or no one signed in, changes nothing.
  static Future<void> verifySession() async {
    try {
      final account = await accountInUse();
      if (account == null) return;
      final sessionId = await liveSessionId();
      if (sessionId.isEmpty) return;
      if (!await _checkSessionOnce(sessionId)) await _endSession(account);
    } catch (_) {
      // Unreachable is not ended; the next call will tell.
    }
  }

  static Future<bool> _checkSessionOnce(String sessionId) => _check ??=
      _sessionStillValid(sessionId).whenComplete(() => _check = null);

  /// Whether [sessionId] is still the signed-in user's session. Throws when
  /// that can't be told (see [sessionInfoOf]).
  static Future<bool> _sessionStillValid(String sessionId) async {
    final account = await accountInUse();
    if (account == null) return false;
    final alive = await isServerSessionAlive(
      url: account.url,
      sessionId: sessionId,
      userId: account.userId,
    );
    // The answer is about the account that was in use when it was asked for.
    if (await switchedSince(account)) throw _serverFailed();
    if (alive) return true;
    // Nor does it say anything about an id that has replaced this one since.
    if (await liveSessionId() != sessionId) throw _serverFailed();
    return false;
  }

  /// Asks Odoo at [url] who [sessionId] belongs to: true only when it is
  /// still [userId]'s live session. Throws when that can't be told (see
  /// [sessionInfoOf]).
  static Future<bool> isServerSessionAlive({
    required String url,
    required String sessionId,
    required int? userId,
  }) async {
    if (url.isEmpty || sessionId.isEmpty) return false;
    final info = await sessionInfoOf(serverUrl: url, sessionId: sessionId);
    final uid = info?['uid'];
    return uid is int && uid > 0 && uid == userId;
  }

  /// What Odoo at [serverUrl] says of [sessionId], or null once it no longer
  /// has that session: its session-expired fault, or a 404 for a database it
  /// no longer serves.
  ///
  /// Throws when that can't be told: the server cannot be reached, a proxy or
  /// Wi-Fi login page answers in its place, or Odoo reports a fault of its
  /// own. None of those ends a session.
  static Future<Map<String, dynamic>?> sessionInfoOf({
    required String serverUrl,
    required String sessionId,
  }) async {
    final server = Uri.parse(Uri.parse(serverUrl).origin);
    var response = await _askForSession(server, sessionId);
    if (response.statusCode == 404) {
      // Odoo 16 and later also answer 404 while PostgreSQL is down. Asked
      // again after the health check, in case it came back in between.
      await _checkDatabaseServer(server);
      response = await _askForSession(server, sessionId);
      if (response.statusCode == 404) return null;
    }
    if (response.statusCode != 200) throw _serverFailed();

    dynamic answer;
    try {
      answer = jsonDecode(response.body);
    } on FormatException {
      throw _serverFailed();
    }
    final error = answer is Map ? answer['error'] : null;
    if (error is Map && (error['code'] == 100 || error['code'] == 404)) {
      return null;
    }
    final result = answer is Map ? answer['result'] : null;
    if (result is! Map) throw _serverFailed();
    return Map<String, dynamic>.from(result);
  }

  static const Duration _checkTimeout = Duration(seconds: 20);

  static Future<http.Response> _askForSession(Uri server, String sessionId) =>
      ioClient
          .post(
            server.replace(path: '/web/session/get_session_info'),
            headers: {
              'Content-Type': 'application/json',
              'Cookie': 'session_id=$sessionId',
              ...skipSessionRotationHeader,
            },
            body: jsonEncode({
              'jsonrpc': '2.0',
              'method': 'call',
              'params': const {},
            }),
          )
          .timeout(_checkTimeout);

  /// Throws while Odoo at [server] reports that it can't reach PostgreSQL, and
  /// while it is not Odoo that answers: a proxy or tunnel can give a 404 for
  /// every page as long as Odoo is stopped.
  ///
  /// Odoo 15 and older have no health page (404), but they end the session
  /// themselves when PostgreSQL is down.
  static Future<void> _checkDatabaseServer(Uri server) async {
    final health = await ioClient
        .get(
          server.replace(
            path: '/web/health',
            queryParameters: const {'db_server_status': '1'},
          ),
        )
        .timeout(_checkTimeout);
    if (health.statusCode == 200 && _isHealthAnswer(health.body)) return;
    if (health.statusCode == 404 && await _odooAnswers(server)) return;
    throw _serverFailed();
  }

  /// Whether [body] is Odoo's health answer. A website that answers in Odoo's
  /// place can give a 200 for every address.
  static bool _isHealthAnswer(String body) {
    try {
      final answer = jsonDecode(body);
      return answer is Map && answer['status'] != null;
    } on FormatException {
      return false;
    }
  }

  /// Whether Odoo itself answers at [server]: every version older than the
  /// health page has this one, with or without a database.
  static Future<bool> _odooAnswers(Uri server) async {
    final response = await ioClient
        .post(
          server.replace(path: '/web/webclient/version_info'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'jsonrpc': '2.0',
            'method': 'call',
            'params': const {},
          }),
        )
        .timeout(_checkTimeout);
    try {
      final answer = jsonDecode(response.body);
      final result = answer is Map ? answer['result'] : null;
      return result is Map && result['server_version'] != null;
    } on FormatException {
      return false;
    }
  }

  static ServerUnreachableException _serverFailed() =>
      ServerUnreachableException(
        'Unable to connect to the server. It may be offline or restarting.',
      );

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

  /// Signs out of [account] once for every call that found its session ended.
  /// Not while an add-account or switch-account flow is open (see
  /// [beginAccountFlow]): that flow replaces or restores the session itself.
  static Future<void> _endSession(AccountInUse account) {
    if (_accountFlowDepth > 0) return Future.value();
    return _ending ??= Future(() async {
      // Signed out already, or another account is in use by now.
      if (await accountInUse() != account) return;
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
      httpClient: odooRpcClient,
    );
    try {
      await client.destroySession().timeout(const Duration(seconds: 10));
    } catch (_) {}
  }

  /// The id the server accepts for the active session now: the live
  /// client's when it belongs to the stored account, else the stored one.
  static Future<String> liveSessionId() async {
    final prefs = await SharedPreferences.getInstance();
    final client = _client;
    if (client != null && _accountOf(client) == _accountInUse(prefs)) {
      final live = client.sessionId?.id ?? '';
      if (live.isNotEmpty) return live;
    }
    return prefs.getString('sessionId') ?? '';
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
    final liveId = client.sessionId?.id ?? '';
    if (liveId.isEmpty || !identical(client, _client)) return;
    final prefs = await SharedPreferences.getInstance();
    // The account may have been switched while the request was in flight;
    // only the one this client was built for may have its id replaced.
    if (_accountOf(client) != _accountInUse(prefs)) return;
    await _replaceSessionId(prefs.getString('sessionId') ?? '', liveId);
  }

  /// Stores the ids Odoo rotates [client]'s session to, starting from [id],
  /// as they arrive: also from calls made straight through the client, and
  /// from a client that has been replaced while its call was running.
  static void _followRotation(OdooClient client, String id) {
    var stored = id;
    client.sessionStream.listen((_) {
      // Empty by now if that answer said the session expired: the cookie it
      // came with is a new, anonymous one.
      final live = client.sessionId?.id ?? '';
      if (live.isEmpty || live == stored) return;
      final previous = stored;
      stored = live;
      unawaited(_replaceSessionId(previous, live));
    });
  }

  /// Puts [id] wherever [previousId] is stored: the active session, the
  /// preferences and the saved accounts.
  static Future<void> _replaceSessionId(String previousId, String id) async {
    if (previousId.isEmpty || id == previousId) return;
    // An id Odoo has replaced itself is about to die: it must not come back.
    if (RenewedSessionIds.latest(id) != id) return;
    RenewedSessionIds.add(previousId, id);
    try {
      final cached = _cachedSession;
      if (cached != null && cached.sessionId == previousId) {
        _cachedSession = cached.copyWith(sessionId: id);
      }
      if (_client?.sessionId?.id == previousId) {
        // Another client followed the rotation. The kept one must not put the
        // old id back ([_persistRotatedSessionId]).
        _client = null;
        _lastAuthTime = null;
      }
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getString('sessionId') == previousId) {
        await prefs.setString('sessionId', id);
      }
      await CommonStorageService().replaceAccountSessionId(previousId, id);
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
    final prefs = await SharedPreferences.getInstance();
    // First of all: a request that is just starting must not find a session
    // to build a client from while the rest is being cleared.
    await prefs.setBool('isLoggedIn', false);
    await clearSessionCache();
    try {
      final hiveService = HiveService();
      await hiveService.initialize();
      await hiveService.clearAllData();
    } catch (_) {}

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
    final database = _storedDatabase(prefs);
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
  /// session or it turns out that it may not use the app: the same as
  /// [clearSessionData], except that the other saved accounts stay. The
  /// account's saved password goes with it, so nothing is left to sign it in
  /// again without the user.
  static Future<void> clearEndedSessionData() async {
    final prefs = await SharedPreferences.getInstance();
    final url = prefs.getString('url') ?? '';
    final database = _storedDatabase(prefs);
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
