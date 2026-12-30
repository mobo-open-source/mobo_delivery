import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:hugeicons/hugeicons.dart';
import '../../../shared/widgets/loaders/loading_widget.dart';
import 'package:odoo_delivery_app/Dashboard/screens/dashboard/pages/dashboard.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/company/session/company_session_manager.dart';
import '../../core/security/self_signed.dart';
import '../../core/session/database_expiry.dart';
import '../../shared/utils/globals.dart';
import '../../shared/widgets/buttons/mobo_button.dart';
import '../../shared/widgets/snackbar.dart';
import '../widgets/login_button.dart';
import '../services/app_install_check.dart';
import '../services/common_storage_service.dart';
import '../services/odoo_server_database.dart';
import '../../shared/utils/odoo_version.dart';

/// A screen that handles Two-Factor Authentication (TOTP) for Odoo login.
///
/// Uses a hidden InAppWebView to automate the standard Odoo web login flow,
/// including credential injection, TOTP code submission, and session cookie extraction.
/// Once authenticated, saves session data and navigates to the Dashboard or shows
/// module-missing warning if the required "Inventory" module is not installed.
class TotpPage extends StatefulWidget {
  final String serverUrl;
  final String database;
  final String username;
  final String password;
  final String protocol;

  /// The account that stays in use if this one may not use the app, when it is
  /// being added or switched to. Null when it is the first to sign in.
  final SignIn? previousSignIn;

  const TotpPage({
    super.key,
    required this.serverUrl,
    required this.database,
    required this.username,
    required this.password,
    required this.protocol,
    this.previousSignIn,
  });

  @override
  State<TotpPage> createState() => _TotpPageState();
}

/// Manages TOTP verification flow using embedded browser automation.
///
/// Responsibilities:
///   - Loads Odoo login page in background InAppWebView
///   - Auto-injects username/password
///   - Handles TOTP page → focuses input & submits code via JS
///   - Extracts session_id cookie on successful login
///   - Saves session & account data
///   - Checks for required modules before proceeding to Dashboard
///
/// The WebView is configured through `initialSettings`, not the deprecated
/// `initialOptions`, which split values per platform and left iOS unset.
class _TotpPageState extends State<TotpPage> {
  InAppWebViewController? _webController;
  final _totpController = TextEditingController();
  String? _error;
  bool _loading = true;
  bool _verifying = false;
  bool _isButtonEnabled = false;
  final _formKey = GlobalKey<FormState>();
  bool _credentialsInjected = false;
  String? sessionId;
  final CommonStorageService _commonStorageService = CommonStorageService();

  /// The scheme in use for this attempt, defaulting to `https`. Mutable
  /// because an account without an explicit scheme on record may need the
  /// other one tried — see [_retryWithOtherSchemeIfPossible].
  late String _activeServerUrl;

  /// Whether a same-scheme retry after a failed load has already happened,
  /// so a server that fails under both schemes reports the failure instead
  /// of retrying forever.
  bool _schemeFallbackAttempted = false;

  /// Safety net for the initial page load.
  ///
  /// Nothing on this screen clears [_loading] unless the webview reaches
  /// `/web/login/totp` or reports an outright error. A server that simply
  /// never finishes — a LAN instance the device cannot route to, or a login
  /// page whose markup [_injectCredentials] does not recognise — therefore
  /// leaves the overlay up for good, with the form dimmed and no way on.
  /// mobo_billing carries the same timer for the same reason.
  Timer? _loadTimeoutTimer;

  /// Arms the load timeout, replacing any attempt already being timed.
  void _startLoadTimeout() {
    _loadTimeoutTimer?.cancel();
    _loadTimeoutTimer = Timer(const Duration(seconds: 25), () {
      if (!mounted || !_loading) return;
      setState(() {
        _loading = false;
        _error =
            'This is taking longer than expected. Please check your '
            'connection and try again.';
      });
    });
  }

  void _cancelLoadTimeout() {
    _loadTimeoutTimer?.cancel();
    _loadTimeoutTimer = null;
  }

  /// [widget.serverUrl] with a scheme, so it can always be parsed as a URI.
  ///
  /// A saved account's URL is not guaranteed to carry one — a caller that
  /// forwards it unmodified (as switching accounts does) can hand this
  /// screen a bare host:port, which crashes every `WebUri(...)` call in this
  /// file outright rather than merely failing to connect.
  static String _withDefaultScheme(String raw) {
    final trimmed = raw.trim();
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return trimmed;
    }
    return 'https://$trimmed';
  }

  @override
  void initState() {
    super.initState();
    CompanySessionManager.beginAccountFlow();
    _activeServerUrl = _withDefaultScheme(widget.serverUrl);
    _startLoadTimeout();
    _clearStaleCookies();
  }

  /// Clears cookies left on this server's domain from an earlier attempt.
  ///
  /// Odoo issues a `session_id` cookie the moment credentials are accepted,
  /// before the TOTP code is ever checked, and — if a prior attempt ticked
  /// "trust this device" — a long-lived `td_id` cookie that skips the TOTP
  /// challenge outright. Either one left over from a previous run of this
  /// screen would let a fresh attempt look successful, or actually bypass
  /// verification, regardless of the code just entered.
  Future<void> _clearStaleCookies() async {
    try {
      await CookieManager.instance().deleteCookies(
        url: WebUri(_activeServerUrl),
      );
    } catch (_) {}
  }

  /// Retries the initial page load under the other scheme, once, when the
  /// failure looks like a transport/TLS problem rather than a genuine 404 or
  /// similar application-level response.
  ///
  /// A saved account's URL may carry no scheme at all, in which case `https`
  /// was only ever this screen's default guess — not something the account
  /// was actually verified against. A server that only speaks plain HTTP (or
  /// whose HTTPS Android's WebView refuses to negotiate, independently of
  /// whether other HTTP clients in this app tolerate it) fails exactly this
  /// way, so the other scheme is worth one try before reporting failure.
  /// Returns `true` if a retry was started.
  Future<bool> _retryWithOtherSchemeIfPossible(String errorDescription) async {
    if (_schemeFallbackAttempted || !_loading) return false;
    if (errorDescription.contains('CLEARTEXT')) return false;

    final current = _activeServerUrl;
    final String flipped;
    if (current.startsWith('https://')) {
      flipped = 'http://${current.substring('https://'.length)}';
    } else if (current.startsWith('http://')) {
      flipped = 'https://${current.substring('http://'.length)}';
    } else {
      return false;
    }

    _schemeFallbackAttempted = true;
    _activeServerUrl = flipped;
    _credentialsInjected = false;
    _startLoadTimeout();

    try {
      await _webController?.loadUrl(
        urlRequest: URLRequest(
          url: WebUri('$_activeServerUrl/web/login?db=${widget.database}'),
        ),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      body: Stack(
        children: [
          Positioned.fill(
            child: Center(
              child: Container(
                decoration: BoxDecoration(
                  color: isDark ? Colors.grey[950] : Colors.grey[50],
                  image: DecorationImage(
                    image: const AssetImage('assets/images/background.png'),
                    fit: BoxFit.cover,
                    colorFilter: ColorFilter.mode(
                      isDark
                          ? Colors.black.withOpacity(1)
                          : Colors.white.withOpacity(1),
                      BlendMode.dstATop,
                    ),
                  ),
                ),
              ),
            ),
          ),

          Positioned.fill(
            child: Opacity(
              opacity: 0.0,
              child: InAppWebView(
                initialUrlRequest: URLRequest(
                  url: WebUri(
                    '$_activeServerUrl/web/login?db=${widget.database}',
                  ),
                ),
                initialSettings: InAppWebViewSettings(
                  javaScriptEnabled: true,
                  cacheEnabled: false,
                  clearCache: true,
                  userAgent:
                      "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
                      "(KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36",
                  useHybridComposition: true,
                  allowContentAccess: true,
                  allowFileAccess: true,
                  mixedContentMode:
                      MixedContentMode.MIXED_CONTENT_ALWAYS_ALLOW,
                  forceDark: ForceDark.AUTO,
                  disableDefaultErrorPage: true,
                ),
                onWebViewCreated: (controller) {
                  _webController = controller;
                },
                onReceivedServerTrustAuthRequest:
                    (controller, challenge) async {
                      return ServerTrustAuthResponse(
                        action: ServerTrustAuthResponseAction.PROCEED,
                      );
                    },

                shouldOverrideUrlLoading: (controller, navigationAction) async {
                  return NavigationActionPolicy.ALLOW;
                },

                onReceivedError: (controller, request, error) async {
                  if (!mounted || _verifying) return;

                  if (await _retryWithOtherSchemeIfPossible(
                    error.description,
                  )) {
                    return;
                  }

                  _cancelLoadTimeout();
                  final description = error.description;
                  setState(() {
                    _loading = false;
                    _error = description.contains('CLEARTEXT')
                        ? 'This server uses plain HTTP, which the device '
                              'blocks. Use an HTTPS address instead.'
                        : 'Failed to load: $description';
                  });
                },
                onLoadStop: (controller, url) async {
                  final urlStr = url?.toString() ?? '';

                  if (urlStr.contains('/web/database/selector') ||
                      urlStr.contains('/web/database/manager')) {
                    await _handleDatabaseSelector();
                    return;
                  }

                  if (urlStr.contains('/web/login') && !_credentialsInjected) {
                    await Future.delayed(const Duration(milliseconds: 800));
                    await _injectCredentials();
                    return;
                  }

                  if (urlStr.contains('/web/login/totp') ||
                      urlStr.contains('totp_token')) {
                    _cancelLoadTimeout();
                    if (mounted) {
                      setState(() {
                        _loading = false;
                      });
                    }
                    await Future.delayed(const Duration(milliseconds: 600));
                    await _focusTotpField();
                    return;
                  }

                  if ((urlStr.contains('/web') ||
                          urlStr.contains('/odoo/discuss') ||
                          urlStr.contains('/odoo') ||
                          urlStr.contains('/odoo/apps') ||
                          urlStr.contains('/website')) &&
                      !urlStr.contains('/login') &&
                      !urlStr.contains('/totp')) {
                    _cancelLoadTimeout();
                    await _extractAndSaveSession();
                  }
                },
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(24.0),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _buildHeader(),
                const SizedBox(height: 20),
                _buildForm(),
              ],
            ),
          ),

          if (_loading)
            Container(
              color: isDark ? Colors.black54 : Colors.white70,
              child: Center(
                child: LoadingWidget(
                  color: Theme.of(context).colorScheme.primary,
                  size: 60,
                  variant: LoadingVariant.staggeredDots,
                ),
              ),
            ),

          Positioned(
            top: 0,
            left: 0,
            child: SafeArea(
              bottom: false,
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: () => Navigator.of(context).pop(),
                  borderRadius: BorderRadius.circular(32),
                  child: Container(
                    height: 64,
                    width: 64,
                    alignment: Alignment.center,
                    child: Icon(
                      HugeIcons.strokeRoundedArrowLeft01,
                      color: Colors.white,
                      size: 24,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Displays dialog informing user they are a portal user and cannot access this app.
  void showPortalUserDialog(BuildContext context) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        titlePadding: const EdgeInsets.fromLTRB(24, 32, 24, 0),
        contentPadding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
        actionsPadding: const EdgeInsets.fromLTRB(24, 0, 24, 32),
        title: Row(
          children: [
            const HugeIcon(
              icon: HugeIcons.strokeRoundedUserBlock01,
              color: AppStyle.primaryColor,
              size: 24,
            ),
            const SizedBox(width: 12),
            Text(
              'Access Restricted',
              style: GoogleFonts.manrope(
                fontWeight: FontWeight.w600,
                fontSize: 18,
                color: Colors.black,
              ),
            ),
          ],
        ),
        content: Text(
          'Your account is a portal user and does not have access to this delivery app. Please contact your administrator to grant the necessary permissions.',
          style: GoogleFonts.manrope(
            fontSize: 15,
            color: Colors.black87,
            height: 1.5,
          ),
        ),
        actions: [
          MoboButton.primary(
            label: 'Back to Login',
            borderRadius: 14,
            onPressed: () {
              Navigator.of(context).pop();
              Navigator.pushNamedAndRemoveUntil(
                context,
                '/login',
                (route) => false,
              );
            },
          ),
        ],
      ),
    );
  }

  /// Displays dialog when required "Inventory" module is not installed.
  void showModuleMissingDialog(BuildContext context) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        titlePadding: const EdgeInsets.fromLTRB(24, 32, 24, 0),
        contentPadding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
        actionsPadding: const EdgeInsets.fromLTRB(24, 0, 24, 32),
        title: Row(
          children: [
            const HugeIcon(
              icon: HugeIcons.strokeRoundedAlertCircle,
              color: AppStyle.primaryColor,
              size: 24,
            ),
            const SizedBox(width: 12),
            Text(
              'Module Missing',
              style: GoogleFonts.manrope(
                fontWeight: FontWeight.w600,
                fontSize: 18,
                color: Colors.black,
              ),
            ),
          ],
        ),
        content: Text(
          'The required "Inventory" module is not installed. Please contact your administrator to enable it.',
          style: GoogleFonts.manrope(
            fontSize: 15,
            color: Colors.black87,
            height: 1.5,
          ),
        ),
        actions: [
          MoboButton.primary(
            label: 'Back to Login',
            borderRadius: 14,
            onPressed: () {
              Navigator.of(context).pop();
            },
          ),
        ],
      ),
    );
  }

  /// Submits the 6-digit TOTP code via JavaScript and monitors login success.
  ///
  /// Performs these steps:
  ///   1. Validates input format (6 digits)
  ///   2. Injects code into the most likely TOTP field
  ///   3. Submits form (button click or native submit)
  ///   4. Waits for the DOM to settle on a result (error banner or logged in)
  ///   5. Asks [_saveSessionData] — the sole source of truth on whether the
  ///      code was correct — to validate the resulting session and save it
  ///   6. Opens the dashboard only if that validation succeeded and the
  ///      account may use the app (see [_accountMayUseApp])
  ///
  /// Shows appropriate error messages on failure.
  Future<void> _submitTotp() async {
    if (_verifying || _webController == null) return;

    setState(() {
      _verifying = true;
      _error = null;
    });

    final totp = _totpController.text.trim();
    if (totp.length != 6 || !RegExp(r'^\d{6}$').hasMatch(totp)) {
      setState(() {
        _error = 'Please enter a valid 6-digit code';
        _verifying = false;
      });
      return;
    }

    try {
      await _webController!.evaluateJavascript(
        source:
            """
  (function() {
    let input = document.querySelector(
      'input[name="totp_token"], input[autocomplete="one-time-code"], input[type="text"][maxlength="6"], input[type="number"][maxlength="6"]'
    );
    if (!input) return "totp_input_not_found";

    input.focus();
    input.value = '$totp';
    ['input', 'change', 'keydown', 'keyup', 'keypress'].forEach(eventType => {
      input.dispatchEvent(new KeyboardEvent(eventType, {key: 'Enter', bubbles: true, cancelable: true}));
    });

    const form = input.closest('form') || document.querySelector('form[action*="/web/login"]');
    if (form) {
      const btn = form.querySelector('button[type="submit"], button.btn-primary, button[name="submit"], button.btn-block');
      if (btn) {
        btn.click();
      } else {
        form.submit();
      }
      return "totp_submitted";
    }
    return "form_not_found";
  })();
  """,
      );

      await Future.delayed(const Duration(seconds: 2));

      for (int i = 0; i < 20; i++) {
        final domState = await _webController!.evaluateJavascript(
          source: """
    (function() {
      const userMenu = document.querySelector('.o_user_menu, .oe_topbar_avatar, .o_apps_switcher, [data-menu="account"]');
      const webClient = document.querySelector('.o_web_client, .o_action_manager');
      const error = document.querySelector('.alert-danger, .o_error_dialog');
      if (error) return 'error';
      if (userMenu || webClient) return 'signed_in';
      return 'pending';
    })();
    """,
        );
        if (domState == 'error') {
          setState(
            () => _error = 'Invalid code or login failed. Please try again.',
          );
          return;
        }
        if (domState == 'signed_in') break;
        await Future.delayed(const Duration(milliseconds: 500));
      }

      final success = await _saveSessionData();
      if (!success) {
        return;
      }

      if (!mounted) return;
      // Nothing may stay underneath: an open account screen would keep the
      // session checks off for as long as the app runs.
      Navigator.pushAndRemoveUntil(
        context,
        PageRouteBuilder(
          pageBuilder: (_, __, ___) => const Dashboard(),
          transitionDuration: const Duration(milliseconds: 300),
          transitionsBuilder: (_, a, __, c) =>
              FadeTransition(opacity: a, child: c),
        ),
        (route) => false,
      );
    } catch (e) {
      setState(() {
        _error = 'Authentication failed. Please try again.';
      });
    } finally {
      if (mounted) setState(() => _verifying = false);
    }
  }

  /// Whether the account that has just signed in may use the app. One that may
  /// not is signed out again, with the reason on screen.
  Future<bool> _accountMayUseApp() async {
    final session = await CompanySessionManager.getCurrentSession();
    if (session != null && session.isPortal) {
      await _turnAway(
        'This account is a portal user and cannot use this app.',
        dialog: showPortalUserDialog,
      );
      return false;
    }

    switch (await AppInstallCheck().evaluateAccess()) {
      case AccessCheckStatus.ok:
        return true;
      case AccessCheckStatus.moduleMissing:
        await _turnAway(
          'The Inventory app is not installed on this database.',
          dialog: showModuleMissingDialog,
        );
      case AccessCheckStatus.noInventoryAccess:
        await _turnAway(
          'This account does not have access to the Inventory app.',
        );
      case AccessCheckStatus.unverified:
        await _turnAway(AppInstallCheck.unverifiedMessage);
    }
    return false;
  }

  /// Undoes the sign-in and tells the user why: with [dialog] on the login
  /// screen, or with [reason] over the account that stays in use.
  Future<void> _turnAway(
    String reason, {
    void Function(BuildContext context)? dialog,
  }) async {
    final previous = widget.previousSignIn;
    if (previous == null) {
      await CompanySessionManager.clearEndedSessionData();
    } else {
      await CompanySessionManager.restoreSignIn(previous);
    }
    if (!mounted) return;

    final navigator = Navigator.of(context);
    if (previous == null) {
      navigator.pushNamedAndRemoveUntil('/login', (route) => false);
    } else {
      navigator.pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const Dashboard()),
        (route) => false,
      );
    }
    if (previous == null && dialog != null) {
      dialog(context);
    } else {
      CustomSnackbar.showError(context, reason);
    }
  }

  /// Saves current URL + credentials to shared preferences history (top 10).
  ///
  /// Normalizes protocol & URL, removes duplicates, keeps most recent first.
  Future<void> _saveUrlHistory({
    required String protocol,
    required String url,
    required String database,
    required String username,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    List<String> history = prefs.getStringList('urlHistory') ?? [];

    String finalProtocol = protocol;
    String finalUrl = url.trim();

    if (finalUrl.startsWith('https://')) {
      finalProtocol = 'https://';
      finalUrl = finalUrl.replaceFirst('https://', '');
    } else if (finalUrl.startsWith('http://')) {
      finalProtocol = 'http://';
      finalUrl = finalUrl.replaceFirst('http://', '');
    }

    final entry = jsonEncode({
      'protocol': finalProtocol,
      'url': finalUrl,
      'db': database,
      'username': username,
    });

    history.removeWhere((e) {
      final d = jsonDecode(e);
      return d['url'] == finalUrl && d['protocol'] == finalProtocol;
    });

    history.insert(0, entry);
    await prefs.setStringList('urlHistory', history.take(10).toList());
  }

  /// Validates the session Odoo issued, and if genuine, saves it.
  ///
  /// This is the sole authority on whether the TOTP code was correct. It
  /// passes the cookie's `session_id` through
  /// [CompanySessionManager.loginAndSaveSession], which resolves it against
  /// the server (`getSessionInfo`) rather than trusting the cookie's mere
  /// presence — Odoo issues a `session_id` cookie as soon as the password is
  /// accepted, well before the TOTP code is checked, so an empty or
  /// short-lived cookie is not evidence of anything. A pending or rejected
  /// 2FA session fails that resolution and is reported as `_error` here;
  /// nothing above this method may override that with a weaker check of its
  /// own.
  Future<bool> _saveSessionData() async {
    try {
      final cookies = await CookieManager.instance().getCookies(
        url: WebUri(_activeServerUrl),
      );

      final sessionCookie = cookies.firstWhere(
        (cookie) => cookie.name == 'session_id',
        orElse: () => Cookie(name: '', value: ''),
      );

      if (sessionCookie.value.isEmpty) {
        setState(() {
          _error = 'Invalid code or login failed. Please try again.';
        });
        return false;
      }

      sessionId = sessionCookie.value;
      // A server that picks its own database sent no name along; the
      // signed-in session knows it.
      final database = widget.database.isNotEmpty
          ? widget.database
          : await OdooServerDatabase.databaseOfSession(
                  serverUrl: _activeServerUrl,
                  sessionId: sessionId!,
                  client: ioClient,
                ) ??
                '';
      // Without it the account cannot be saved; reported below like any other
      // failed sign-in.
      if (database.isEmpty) {
        throw Exception('The server did not report its database.');
      }
      final bool success;
      try {
        success = await CompanySessionManager.loginAndSaveSession(
          serverUrl: _activeServerUrl,
          database: database,
          userLogin: widget.username.trim(),
          password: widget.password.trim(),
          session_Id: sessionId,
          timeout: const Duration(seconds: 20),
        );
      } on DatabaseExpiredException {
        // The code was right; the database behind it is out of subscription.
        setState(() {
          _error = DatabaseExpiredException.message;
        });
        return false;
      }

      if (!success) {
        setState(() {
          _error = 'Invalid code or login failed. Please try again.';
        });
        return false;
      }

      // Before the account is saved, so one that is turned away leaves
      // nothing behind.
      if (!await _accountMayUseApp()) return false;

      await _saveUrlHistory(
        protocol: widget.protocol,
        url: _activeServerUrl,
        database: database,
        username: widget.username.trim(),
      );

      final session = await CompanySessionManager.getCurrentSession();
      String profileImage = '';
      if (session?.userId != null) {
        try {
          final res = await CompanySessionManager.callKwWithCompany({
            'model': 'res.users',
            'method': 'read',
            'args': [
              [session!.userId],
              ['image_1920'],
            ],
            'kwargs': {},
          });
          if (res is List && res.isNotEmpty) {
            final raw = odooBinaryContent((res.first as Map)['image_1920']);
            if (raw is String && raw.isNotEmpty && raw != 'false') {
              profileImage = raw;
            }
          }
        } catch (_) {}
      }
      await _commonStorageService.saveAccount({
        'userName': session?.userName,
        'userLogin': session?.userLogin,
        'userId': session?.userId,
        'sessionId': session?.sessionId,
        'serverVersion': session?.serverVersion,
        'userLang': session?.userLang,
        'partnerId': session?.partnerId,
        'userTimezone': session?.userTimezone,
        'companyId': session?.companyId,
        'companyName': session?.companyName,
        'isSystem': session?.isSystem,
        'allowedCompanyIds': session?.allowedCompanyIds,
        'url': _activeServerUrl,
        'database': database,
        'image': profileImage,
      });

      final prefs = await SharedPreferences.getInstance();

      await prefs.remove('logoutAction');

      // Not the session itself: the sign-in has stored it, and Odoo may have
      // replaced or ended it since.
      await prefs.setString('username', widget.username);
      await prefs.setString('database', database);
      await prefs.setBool('logoutAction', false);
      await prefs.setString('lastUsername', widget.username.trim());

      await prefs.setInt(
        'loginTimestamp',
        DateTime.now().millisecondsSinceEpoch,
      );

      return true;
    } catch (e) {
      setState(() {
        _error = 'Invalid code or login failed. Please try again.';
      });
      return false;
    }
  }

  /// Injects username and password into the Odoo login form using JavaScript.
  ///
  /// Waits briefly for DOM readiness, finds login/password fields,
  /// sets values safely (JSON-encoded), and triggers form submission.
  /// Marks injection as done to prevent repeated attempts.
  Future<void> _injectCredentials() async {
    if (_credentialsInjected) return;

    final safeUser = jsonEncode(widget.username);
    final safePass = jsonEncode(widget.password);
    final safeDb = jsonEncode(widget.database);

    final result = await _webController?.evaluateJavascript(
      source:
          """
      (function() {
        const login = document.querySelector('input[name="login"], input[type="email"]');
        const password = document.querySelector('input[name="password"]');
        const db = document.querySelector('input[name="db"], select[name="db"]');
        const form = document.querySelector('form[action*="/web/login"]');

        if (!login || !password || !form) return "missing";

        login.value = $safeUser;
        password.value = $safePass;
        if (db) {
          if (db.tagName === 'INPUT') db.value = $safeDb;
          else db.value = $safeDb;
        }

        const btn = form.querySelector('button[type="submit"]');
        if (btn) btn.click();
        else form.requestSubmit();

        return "submitted";
      })();
    """,
    );

    if (result == "submitted") {
      _credentialsInjected = true;
    }
  }

  /// Focuses and selects the TOTP input field when the page is ready.
  Future<void> _focusTotpField() async {
    await _webController?.evaluateJavascript(
      source: """
      const input = document.querySelector('input[name="totp_token"], input[autocomplete="one-time-code"]');
      if (input) {
        input.focus();
        input.select();
      }
    """,
    );
  }

  /// Selects the correct database in the database selector page (if shown).
  Future<void> _handleDatabaseSelector() async {
    await _webController?.evaluateJavascript(
      source:
          """
      const select = document.querySelector('select[name="db"]');
      if (select) {
        select.value = '${widget.database}';
        const btn = document.querySelector('button[type="submit"]');
        if (btn) btn.click();
      }
    """,
    );
  }

  Future<void> _extractAndSaveSession() async {
    final currentUrl = await _webController?.getUrl();
    if (currentUrl == null) return;

    final cookies = await CookieManager.instance().getCookies(url: currentUrl);
    final sessionCookie = cookies.firstWhere(
      (c) => c.name == 'session_id',
      orElse: () => Cookie(name: 'session_id', value: ''),
    );

    if (sessionCookie.value.isEmpty) {
      setState(() => _error = "Login failed. Please try again.");
      return;
    }
  }

  /// Builds the visual header with icon, title, description and server info.
  Widget _buildHeader() {
    return Column(
      children: [
        Icon(
          HugeIcons.strokeRoundedTwoFactorAccess,
          color: Colors.white,
          size: 48,
        ),
        const SizedBox(height: 24),
        Text(
          'Two-factor Authentication',
          style: GoogleFonts.manrope(
            fontWeight: FontWeight.w600,
            color: Colors.white,
            fontSize: 20,
          ),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 16),
        Text(
          'To login, enter below the six-digit authentication code provided by your Authenticator app.',
          style: GoogleFonts.manrope(
            fontSize: 14,
            color: Colors.white70,
            height: 1.4,
          ),
          textAlign: TextAlign.center,
        ),
        if (widget.serverUrl.isNotEmpty) ...[
          const SizedBox(height: 16),
          Text(
            'Server: ${widget.serverUrl}',
            style: GoogleFonts.manrope(
              fontSize: 12,
              color: Colors.white60,
              fontWeight: FontWeight.w500,
            ),
            textAlign: TextAlign.center,
          ),
        ],
      ],
    );
  }

  /// Builds the TOTP input form with validation, error display and submit button.
  Widget _buildForm() {
    return Form(
      key: _formKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextFormField(
            controller: _totpController,
            keyboardType: TextInputType.number,
            enabled: !_loading || !_verifying,
            validator: (value) {
              if (value == null || value.trim().isEmpty) {
                return 'TOTP is required';
              }
              return null;
            },
            onChanged: (value) {
              setState(() {
                _isButtonEnabled = value.trim().isNotEmpty;
                _formKey.currentState?.validate();
                if (_error != null) _error = null;
              });
            },
            cursorColor: Colors.black,
            style: GoogleFonts.manrope(
              fontSize: 14,
              fontWeight: FontWeight.w400,
              color: Colors.black,
            ),
            decoration: InputDecoration(
              hintText: 'Enter TOTP Code',
              hintStyle: GoogleFonts.manrope(
                fontSize: 14,
                fontWeight: FontWeight.w400,
                color: Colors.black.withOpacity(.4),
              ),
              prefixIcon: const Icon(HugeIcons.strokeRoundedSmsCode, size: 20),
              prefixIconColor: MaterialStateColor.resolveWith(
                (states) => states.contains(MaterialState.disabled)
                    ? Colors.black26
                    : Colors.black54,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
              filled: true,
              fillColor: Colors.white,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 20,
                vertical: 16,
              ),
              errorStyle: const TextStyle(color: Colors.white),
              errorBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(color: Colors.red[900]!, width: 1.0),
              ),
              focusedErrorBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: const BorderSide(color: Colors.white, width: 1.5),
              ),
            ),
          ),
          const SizedBox(height: 10),

          AnimatedContainer(
            duration: const Duration(milliseconds: 300),
            height: _error != null ? 48 : 0,
            child: _error != null
                ? Padding(
                    padding: const EdgeInsets.only(bottom: 8.0),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Icon(
                          HugeIcons.strokeRoundedAlertCircle,
                          color: Colors.white,
                          size: 18,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _error!,
                            style: GoogleFonts.manrope(
                              color: Colors.white,
                              fontSize: 12,
                              fontWeight: FontWeight.w400,
                            ),
                          ),
                        ),
                      ],
                    ),
                  )
                : null,
          ),

          const SizedBox(height: 20),

          LoginButton(
            text: 'Authenticate',
            isLoading: _verifying,
            loadingWidget: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  'Authenticating',
                  style: GoogleFonts.manrope(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 12),
                const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(
                    color: Colors.white,
                    strokeWidth: 2.5,
                  ),
                ),
              ],
            ),
            onPressed: (_verifying || !_isButtonEnabled) ? null : _submitTotp,
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    CompanySessionManager.endAccountFlow();
    _loadTimeoutTimer?.cancel();
    _webController?.dispose();
    _totpController.dispose();
    super.dispose();
  }
}
