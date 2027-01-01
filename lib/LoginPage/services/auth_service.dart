import 'dart:convert';

import 'package:local_auth/local_auth.dart';
import 'package:odoo_rpc/odoo_rpc.dart';
import '../../core/security/self_signed.dart';
import '../models/auth_model.dart';
import '../models/session_model.dart';
import '../../shared/utils/odoo_version.dart';

/// Credentials were correct, but the account has TOTP-based two-factor
/// authentication enabled — Odoo handed back a partial (`uid: false`)
/// session pending a verification code, identified by [pendingSessionId].
class TwoFactorRequiredException implements Exception {
  final String pendingSessionId;

  TwoFactorRequiredException(this.pendingSessionId);

  @override
  String toString() => 'TwoFactorRequiredException: verification code required';
}

/// Handles all authentication-related operations:
/// - Biometric authentication (Local device security)
/// - Odoo session authentication (Server-side login)
/// - Session-based RPC calls
/// - Session metadata extraction (company, permissions, version info)
class AuthService {
  /// Local device biometric authentication handler
  final LocalAuthentication _auth = LocalAuthentication();

  /// Performs biometric authentication using device security.
  ///
  /// Flow:
  /// 1. Check the device can authenticate at all (biometrics or passcode)
  /// 2. Prompt user authentication
  ///
  /// Returns:
  /// - success → Authenticated
  /// - failure → User cancelled / failed authentication
  /// - unavailable → Biometrics not available on device
  /// - error → Unexpected runtime error
  ///
  /// Gated on [LocalAuthentication.isDeviceSupported], the same check the
  /// Settings toggle uses to switch the lock on. Gating on enrolled
  /// biometrics instead meant a device with only a passcode (or a simulator
  /// with no Face ID enrolled) could turn the lock on but was then reported
  /// "unavailable" at launch, which the lock screen treats as a pass.
  Future<AuthenticationResult> authenticateWithBiometrics() async {
    try {
      final bool deviceSupported = await _auth.isDeviceSupported();

      if (deviceSupported) {
        try {
          final bool authenticate = await _auth.authenticate(
            localizedReason: 'Authenticate to access the app',
            options: const AuthenticationOptions(
              stickyAuth: true,
              biometricOnly: false,
            ),
          );
          return authenticate
              ? AuthenticationResult.success
              : AuthenticationResult.failure;
        } catch (_) {
          return AuthenticationResult.error;
        }
      } else {
        return AuthenticationResult.unavailable;
      }
    } catch (_) {
      return AuthenticationResult.error;
    } finally {
      /// Ensures biometric session is properly closed
      await _auth.stopAuthentication();
    }
  }

  /// Extracts major version number from Odoo server version string.
  ///
  /// Example:
  /// - "17.0+e" → 17
  /// - "16.3" → 16
  int parseMajorVersion(String serverVersion) =>
      odooMajorVersion(serverVersion);

  /// Tells "wrong password" apart from "correct password, 2FA pending".
  ///
  /// Odoo's `/web/session/authenticate` reports both identically — `uid:
  /// false` either way — so a failed [OdooClient.authenticate] call alone
  /// cannot distinguish them. This repeats the same request directly and
  /// reads the raw response: Odoo only issues a `session_id` when the
  /// credentials were actually accepted and a TOTP code is still pending.
  /// Returns that pending session id, or `null` if this was a genuine
  /// authentication failure (or the probe itself could not be completed).
  Future<String?> _detectPendingTwoFactor({
    required String url,
    required String database,
    required String username,
    required String password,
  }) async {
    try {
      final response = await ioClient.post(
        Uri.parse('$url/web/session/authenticate'),
        headers: {
          'Content-Type': 'application/json',
          'X-Requested-With': 'XMLHttpRequest',
        },
        body: jsonEncode({
          'jsonrpc': '2.0',
          'method': 'call',
          'params': {'db': database, 'login': username, 'password': password},
          'id': 1,
        }),
      );

      final data = jsonDecode(response.body);
      final result = data['result'];
      if (result is! Map || (result['uid'] != false && result['uid'] != null)) {
        return null;
      }

      final cookieSessionId = _sessionIdFromSetCookie(
        response.headers['set-cookie'],
      );
      if (cookieSessionId != null && cookieSessionId.isNotEmpty) {
        return cookieSessionId;
      }

      final bodySessionId = result['session_id'];
      if (bodySessionId is String && bodySessionId.isNotEmpty) {
        return bodySessionId;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  String? _sessionIdFromSetCookie(String? setCookie) {
    if (setCookie == null) return null;
    return RegExp(r'session_id=([^;]+)').firstMatch(setCookie)?.group(1);
  }

  /// Validates [sessionId] against the server and returns its session info.
  ///
  /// A session Odoo has not fully authenticated — pending 2FA, expired, or
  /// never valid — reports this by either an RPC error or a `uid` of `null`/
  /// `false` in an otherwise-normal response; both are treated as failure
  /// here rather than being passed through, since a caller that only reads
  /// `uid` off the returned map cannot otherwise tell "not signed in" apart
  /// from a real session.
  Future<Map<String, dynamic>> getSessionInfo(
    String url,
    String sessionId,
  ) async {
    final response = await ioClient.post(
      Uri.parse('$url/web/session/get_session_info'),
      headers: {
        'Content-Type': 'application/json',
        'X-Requested-With': 'XMLHttpRequest',
        'Origin': url,
        'Cookie': 'session_id=$sessionId',
        ...skipSessionRotationHeader,
      },
      body: jsonEncode({
        "jsonrpc": "2.0",
        "method": "call",
        "params": {},
        "id": 1,
      }),
    );

    final data = jsonDecode(response.body);
    if (data['error'] != null) {
      throw Exception('Session is no longer valid.');
    }
    final result = data['result'];
    if (result is! Map || result['uid'] == null || result['uid'] == false) {
      throw Exception('Session is no longer valid.');
    }
    return Map<String, dynamic>.from(result);
  }

  /// Generic RPC call using existing session cookie.
  ///
  /// Allows calling any Odoo model method using raw JSON-RPC.
  Future<dynamic> callKwWithSession({
    required String url,
    required String sessionId,
    required Map<String, dynamic> payload,
  }) async {
    final res = await ioClient.post(
      Uri.parse('$url/web/dataset/call_kw'),
      headers: {
        'Content-Type': 'application/json',
        'X-Requested-With': 'XMLHttpRequest',
        'Cookie': 'session_id=$sessionId',
        ...skipSessionRotationHeader,
      },
      body: jsonEncode(payload),
    );

    final data = jsonDecode(res.body);
    if (data['error'] != null) throw data['error'];
    return data['result'];
  }

  /// Reads the user's current and allowed companies in a single call,
  /// returning empty values rather than throwing if the server refuses.
  ///
  /// Mirrors `OdooSessionManager._fetchUserCompanies` in mobo_inventory.
  Future<Map<String, dynamic>> _fetchUserCompanies(
    String url,
    String sessionId,
    int userId,
  ) async {
    try {
      final result = await callKwWithSession(
        url: url,
        sessionId: sessionId,
        payload: {
          "jsonrpc": "2.0",
          "method": "call",
          "params": {
            "model": "res.users",
            "method": "read",
            "args": [
              [userId],
              ["company_id", "company_ids"],
            ],
            "kwargs": {},
          },
          "id": 1,
        },
      );

      if (result is List && result.isNotEmpty) {
        final userData = result[0];
        return {
          'company_id': userData['company_id'],
          'company_ids':
              (userData['company_ids'] as List?)?.whereType<int>().toList() ??
              <int>[],
        };
      }
      return {};
    } catch (_) {
      return {};
    }
  }

  /// Whether this user is a portal user, defaulting to `false` when the
  /// server will not answer — the app only uses this to turn portal users
  /// away, so an unanswered check must not lock out a legitimate user.
  Future<bool> _isPortalUser({
    required String url,
    required String sessionId,
    required int userId,
    required int majorVersion,
  }) async {
    try {
      final result = await callKwWithSession(
        url: url,
        sessionId: sessionId,
        payload: {
          "jsonrpc": "2.0",
          "method": "call",
          "params": {
            "model": "res.users",
            "method": "has_group",
            "args": majorVersion >= 18
                ? [userId, "base.group_portal"]
                : ["base.group_portal"],
            "kwargs": {},
          },
          "id": 1,
        },
      );
      return result == true;
    } catch (_) {
      return false;
    }
  }

  /// [value] when it is a text. Odoo sends `false` for an empty field, such as
  /// the timezone of a user who has none, and `??` lets that through.
  static String? _text(Object? value) => value is String ? value : null;

  /// Parses company field from Odoo responses.
  ///
  /// Handles both formats:
  /// - [id, name]
  /// - { id, name/display_name }
  Map<String, dynamic>? _parseCompany(dynamic value) {
    if (value == null) return null;

    if (value is List && value.length >= 2) {
      return {'id': value[0], 'name': value[1]};
    }

    if (value is Map) {
      return {
        'id': value['id'],
        'name': value['display_name'] ?? value['name'],
      };
    }
    return null;
  }

  /// Main Odoo authentication method.
  ///
  /// Supports two flows:
  /// 1. Session-based authentication (Existing session cookie)
  /// 2. Username/password authentication
  ///
  /// Returns SessionModel containing:
  /// - User details
  /// - Company info
  /// - Permissions (System user check)
  /// - Allowed companies
  /// - Server version metadata
  Future<SessionModel?> authenticateOdoo({
    required String url,
    required String database,
    required String username,
    required String password,
    sessionId,
  }) async {
    try {
      final client = OdooClient(url, httpClient: odooRpcClient);
      final session;
      int userId = 0;

      /// -------------------------
      /// SESSION COOKIE LOGIN FLOW
      /// -------------------------
      if (sessionId != null) {
        final sessionInfo = await getSessionInfo(url, sessionId);

        final mismatch = resumedSessionMismatch(
          sessionInfo: sessionInfo,
          expectedDatabase: database,
          expectedLogin: username,
        );
        if (mismatch != null) throw Exception(mismatch);

        final int userId = sessionInfo['uid'];
        // Tolerated rather than cast: a session payload without it would
        // otherwise fail the resume with a bare type error that says nothing
        // about what went wrong.
        final String serverVersion = (sessionInfo['server_version'] ?? '')
            .toString();
        final int majorVersion = parseMajorVersion(serverVersion);

        final companyData = await _fetchUserCompanies(url, sessionId, userId);
        final company = _parseCompany(companyData['company_id']);
        final List<int> allowedCompanyIds =
            (companyData['company_ids'] as List<int>?) ?? [];

        final bool isSystem = sessionInfo['is_system'] == true;
        final userContext = sessionInfo['user_context'];
        final bool isPortal = await _isPortalUser(
          url: url,
          sessionId: sessionId,
          userId: userId,
          majorVersion: majorVersion,
        );

        return SessionModel(
          sessionId: sessionId,
          userId: userId,
          userLogin: _text(sessionInfo['username']),
          userName: _text(sessionInfo['name']),
          serverVersion: serverVersion,
          version: majorVersion,
          userLang:
              _text(sessionInfo['lang']) ??
              (userContext is Map ? _text(userContext['lang']) : null),
          userTimezone:
              _text(sessionInfo['tz']) ??
              (userContext is Map ? _text(userContext['tz']) : null),
          partnerId: sessionInfo['partner_id'],
          companyId: company?['id'],
          companyName: company?['name'],
          isSystem: isSystem,
          isPortal: isPortal,
          allowedCompanyIds: allowedCompanyIds,
        );
      } else {
        /// -------------------------
        /// USERNAME PASSWORD LOGIN
        /// -------------------------
        try {
          session = await client.authenticate(database, username, password);
        } catch (e) {
          final pendingSessionId = await _detectPendingTwoFactor(
            url: url,
            database: database,
            username: username,
            password: password,
          );
          if (pendingSessionId != null) {
            throw TwoFactorRequiredException(pendingSessionId);
          }
          rethrow;
        }
        userId = session.userId;

        if (session != null) {
          final userData = await client.callKw({
            'model': 'res.users',
            'method': 'read',
            'args': [
              [userId],
              ['company_id'],
            ],
            'kwargs': {},
          });
          final int majorVersion = parseMajorVersion(session.serverVersion);

          bool isSystem = false;
          bool isPortal = false;

          if (majorVersion >= 18) {
            isSystem = await client.callKw({
              'model': 'res.users',
              'method': 'has_group',
              'args': [session.userId, 'base.group_system'],
              'kwargs': {},
            });
            isPortal = await client.callKw({
              'model': 'res.users',
              'method': 'has_group',
              'args': [session.userId, 'base.group_portal'],
              'kwargs': {},
            });
          } else {
            isSystem = await client.callKw({
              'model': 'res.users',
              'method': 'has_group',
              'args': ['base.group_system'],
              'kwargs': {},
            });
            isPortal = await client.callKw({
              'model': 'res.users',
              'method': 'has_group',
              'args': ['base.group_portal'],
              'kwargs': {},
            });
          }

          List<int> allowedCompanyIds = [];
          if (majorVersion >= 13) {
            final companiesRes = await client.callKw({
              'model': 'res.users',
              'method': 'read',
              'args': [
                [session.userId],
                ['company_ids'],
              ],
              'kwargs': {},
            });
            if (companiesRes is List && companiesRes.isNotEmpty) {
              allowedCompanyIds =
                  (companiesRes[0]['company_ids'] as List?)?.cast<int>() ?? [];
            }
          }
          return SessionModel(
            sessionId: session.id,
            userName: session.userName,
            userLogin: session.userLogin?.toString(),
            userId: session.userId,
            serverVersion: session.serverVersion,
            userLang: session.userLang,
            partnerId: session.partnerId,
            userTimezone: session.userTz,
            companyId: userData.isNotEmpty
                ? userData[0]['company_id'][0]
                : null,
            companyName: userData.isNotEmpty
                ? userData[0]['company_id'][1]
                : null,
            isSystem: isSystem,
            isPortal: isPortal,
            version: majorVersion,
            allowedCompanyIds: allowedCompanyIds,
          );
        }
      }
      return null;
    } catch (e) {
      rethrow;
    }
  }
}

/// Describes why a resumed session does not belong to the account being
/// signed in, or `null` when it is a legitimate match.
///
/// A saved session id is only a *candidate* — the server decides whose it
/// actually is. Without this check a stale id is accepted for whatever
/// session it still maps to, and the caller then stores it alongside the
/// database and login it *asked* for. That mismatched pair looks like a
/// successful sign-in — the greeting even shows the right name — while every
/// subsequent RPC is rejected, which is far harder to diagnose than a failed
/// login would have been. Rejecting the resume is always safe: the caller
/// falls back to ordinary password authentication.
///
/// Fields absent from the payload are not treated as mismatches, so an older
/// or trimmed `session_info` never blocks a resume that would have worked.
String? resumedSessionMismatch({
  required Map<String, dynamic> sessionInfo,
  required String expectedDatabase,
  required String expectedLogin,
}) {
  final sessionDb = (sessionInfo['db'] ?? '').toString().trim();
  if (sessionDb.isNotEmpty &&
      expectedDatabase.trim().isNotEmpty &&
      sessionDb != expectedDatabase.trim()) {
    return 'Saved session belongs to database "$sessionDb", '
        'not "${expectedDatabase.trim()}".';
  }

  final sessionLogin = (sessionInfo['username'] ?? '').toString().trim();
  if (sessionLogin.isNotEmpty &&
      expectedLogin.trim().isNotEmpty &&
      sessionLogin.toLowerCase() != expectedLogin.trim().toLowerCase()) {
    return 'Saved session belongs to user "$sessionLogin", '
        'not "${expectedLogin.trim()}".';
  }

  return null;
}
