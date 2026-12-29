/// Represents the authenticated user's session data received from the server
/// after successful login/authentication.
///
/// This model typically contains:
/// - User identification details
/// - Session identifier
/// - Company/multi-company context
/// - Server metadata
/// - Permissions/system flags
///
/// Usually created by parsing the response from a login or session-check endpoint
/// (e.g., Odoo-style `/web/session/get_session_info` or similar APIs).
class SessionModel {
  final String? userName;
  final String? userLogin;
  final int? userId;
  final String sessionId;
  final String? serverVersion;
  final String? userLang;
  final int? partnerId;
  final String? userTimezone;
  final int? companyId;
  final String? companyName;
  final bool isSystem;
  final bool isPortal;
  final int? version;
  final List<int> allowedCompanyIds;

  SessionModel({
    required this.sessionId,
    this.userName,
    this.userLogin,
    this.userId,
    this.serverVersion,
    this.userLang,
    this.partnerId,
    this.userTimezone,
    this.companyId,
    this.companyName,
    this.isSystem = false,
    this.isPortal = false,
    this.version,
    this.allowedCompanyIds = const [],
  });

  /// The same session under another id, or with another company selected.
  SessionModel copyWith({
    String? sessionId,
    int? companyId,
    List<int>? allowedCompanyIds,
  }) => SessionModel(
    sessionId: sessionId ?? this.sessionId,
    userName: userName,
    userLogin: userLogin,
    userId: userId,
    serverVersion: serverVersion,
    userLang: userLang,
    partnerId: partnerId,
    userTimezone: userTimezone,
    companyId: companyId ?? this.companyId,
    companyName: companyName,
    isSystem: isSystem,
    isPortal: isPortal,
    version: version,
    allowedCompanyIds: allowedCompanyIds ?? this.allowedCompanyIds,
  );
}
