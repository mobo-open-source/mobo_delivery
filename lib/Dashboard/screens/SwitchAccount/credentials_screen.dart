import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:hugeicons/hugeicons.dart';
import '../../../shared/widgets/buttons/mobo_button.dart';
import '../../../shared/widgets/loaders/loading_widget.dart';
import '../../../LoginPage/widgets/login_button.dart';
import 'package:odoo_delivery_app/Dashboard/screens/dashboard/pages/dashboard.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../LoginPage/models/session_model.dart';
import '../../../LoginPage/services/app_install_check.dart';
import '../../../LoginPage/services/auth_service.dart';
import '../../../LoginPage/services/odoo_server_database.dart';
import '../../../core/session/database_expiry.dart';
import '../../../shared/utils/odoo_error_message.dart';
import '../../../LoginPage/views/totp_page.dart';
import '../../../core/company/session/company_session_manager.dart';
import '../../../core/security/self_signed.dart';
import '../../../shared/utils/globals.dart';
import '../../services/storage_service.dart';
import '../../../shared/utils/odoo_version.dart';

/// Screen used to add or switch user credentials for a specific server.
///
/// Requires server connection details such as:
/// • Server URL
/// • Database name
/// • Protocol (HTTP/HTTPS)
/// • Original URL input
///
/// Allows the user to authenticate and store session data locally.
class SwitchCredentialsScreen extends StatefulWidget {
  final String serverUrl;
  final String database;

  /// The server hides its database list (`list_db = False`) but picks its own
  /// database: [database] is empty and the sign-in learns the name.
  final bool serverPicksDatabase;
  final String protocol;
  final String urlInput;
  final SessionModel session;

  const SwitchCredentialsScreen({
    super.key,
    required this.serverUrl,
    required this.database,
    this.serverPicksDatabase = false,
    required this.protocol,
    required this.urlInput,
    required this.session,
  });

  @override
  State<SwitchCredentialsScreen> createState() =>
      _SwitchCredentialsScreenState();
}

/// Manages state and business logic for [SwitchCredentialsScreen].
///
/// Handles:
/// • Credential validation
/// • Account login and session storage
/// • URL history management
/// • Module installation verification
/// • Error handling and user feedback
class _SwitchCredentialsScreenState extends State<SwitchCredentialsScreen> {
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  final _formKey = GlobalKey<FormState>();
  bool _isLoading = false;
  bool _isPasswordVisible = false;
  String? _errorMessage;

  /// [SwitchCredentialsScreen.database], or the name the sign-in learnt for a
  /// [SwitchCredentialsScreen.serverPicksDatabase] server.
  late String _database = widget.database;

  @override
  void initState() {
    super.initState();
    CompanySessionManager.beginAccountFlow();
  }

  @override
  void dispose() {
    CompanySessionManager.endAccountFlow();
    super.dispose();
  }

  /// Goes back to the account that was in use before one that may not use the
  /// app signed in.
  Future<void> _turnAway(SignIn? previous) => previous == null
      ? CompanySessionManager.clearEndedSessionData()
      : CompanySessionManager.restoreSignIn(previous);

  /// Saves server URL details into local URL history storage.
  ///
  /// Ensures:
  /// • Protocol is normalized (HTTP/HTTPS)
  /// • Duplicate entries are removed
  /// • Maximum of 10 recent entries are stored
  ///
  /// Uses SharedPreferences for persistence.
  Future<void> _saveUrlHistoryWithProtocol(
    String protocol,
    String url,
    String database,
    String username,
  ) async {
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

  /// Validates credentials and performs account login process.
  ///
  /// Flow:
  /// • Validates form inputs
  /// • Normalizes server URL and protocol
  /// • Authenticates user using session manager
  /// • Stores session and account data locally
  /// • Saves URL history and last used username
  /// • Checks required modules installation
  /// • Navigates to dashboard or login based on validation
  ///
  /// Handles:
  /// • Two factor authentication redirection
  /// • Network and server error mapping
  Future<void> _addAccount() async {
    if (!_formKey.currentState!.validate()) return;

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      String finalUrl = widget.serverUrl.trim();
      String finalProtocol = widget.protocol;

      if (finalUrl.startsWith('https://')) {
        finalProtocol = 'https://';
        finalUrl = finalUrl.replaceFirst('https://', '');
      } else if (finalUrl.startsWith('http://')) {
        finalProtocol = 'http://';
        finalUrl = finalUrl.replaceFirst('http://', '');
      }
      final url = '$finalProtocol$finalUrl';

      // A server that hides its database list names the database it picks
      // only to a signed-in user. Its login-form session is kept as the
      // app's sign-in, so the account shows once in Odoo's Devices list.
      String? signedInSessionId;
      if (widget.serverPicksDatabase && _database.isEmpty) {
        final signedIn = await OdooServerDatabase.signInOnServerDatabase(
          serverUrl: url,
          login: _usernameController.text.trim(),
          password: _passwordController.text.trim(),
          client: ioClient,
        );
        _database = signedIn.database;
        signedInSessionId = signedIn.sessionId;
      }

      // Read before the sign-in replaces it.
      final previous = await CompanySessionManager.currentSignIn();
      final success = await CompanySessionManager.loginAndSaveSession(
        serverUrl: url,
        database: _database,
        userLogin: _usernameController.text.trim(),
        password: _passwordController.text.trim(),
        session_Id: signedInSessionId,
        timeout: const Duration(seconds: 20),
      );

      if (!success) throw Exception("Authentication failed.");

      final session = await CompanySessionManager.getCurrentSession();

      if (session != null && session.isPortal) {
        await _turnAway(previous);
        if (mounted) showPortalUserDialog(context);
        return;
      }

      // Before the account is saved, so one that is turned away leaves
      // nothing behind.
      final access = await AppInstallCheck().evaluateAccess();
      // The user may have left this screen by now; the account in use stays.
      if (access != AccessCheckStatus.ok || !mounted) {
        await _turnAway(previous);
        if (!mounted) return;
        if (access == AccessCheckStatus.noInventoryAccess) {
          showInventoryAccessDialog(context);
        } else if (access == AccessCheckStatus.moduleMissing) {
          showModuleMissingDialog(context);
        } else {
          setState(() => _errorMessage = AppInstallCheck.unverifiedMessage);
        }
        return;
      }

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

      final storageService = DashboardStorageService();
      await storageService.saveAccount({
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
        'allowedCompanyIds': session?.allowedCompanyIds ?? [],
        'isSystem': session?.isSystem,
        'url': url,
        'database': _database,
        'selectedDatabase': _database,
        'image': profileImage,
      });

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('lastUsername', _usernameController.text.trim());

      await _saveUrlHistoryWithProtocol(
        widget.protocol,
        finalUrl,
        _database,
        _usernameController.text.trim(),
      );

      if (!mounted) return;
      Navigator.of(context).pushAndRemoveUntil(
        PageRouteBuilder(
          pageBuilder: (context, animation, secondaryAnimation) =>
              const Dashboard(),
          transitionDuration: const Duration(milliseconds: 300),
          reverseTransitionDuration: const Duration(milliseconds: 300),
          transitionsBuilder: (context, animation, secondaryAnimation, child) {
            return FadeTransition(opacity: animation, child: child);
          },
        ),
        (route) => false,
      );
    } catch (e) {
      if (e is TwoFactorRequiredException ||
          e is ServerDatabaseTwoFactorRequired) {
        final previous = await CompanySessionManager.currentSignIn();
        if (mounted) {
          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => TotpPage(
                protocol: widget.protocol,
                serverUrl: widget.serverUrl,
                // Empty for a server that picks its own database: the code
                // page signs in through the login form, which needs none.
                database: _database,
                username: _usernameController.text.trim(),
                password: _passwordController.text.trim(),
                previousSignIn: previous,
              ),
            ),
          );
        }
        return;
      }
      if (e is DatabaseExpiredException) {
        // Returned to the database screen, where choosing another database is
        // the only useful next step.
        if (mounted) {
          Navigator.of(context).pop(DatabaseExpiredException.message);
        }
        return;
      }
      if (mounted) {
        setState(
          () => _errorMessage = e is ServerDatabaseSignInException
              ? e.message
              : _mapError(e),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  /// Displays a blocking dialog when the account is a portal user.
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
                fontWeight: FontWeight.bold,
                fontSize: 20,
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
            label: 'Back to Add Account',
            borderRadius: 14,
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
  }

  void showInventoryAccessDialog(BuildContext context) {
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
              'No Inventory Access',
              style: GoogleFonts.manrope(
                fontWeight: FontWeight.bold,
                fontSize: 20,
                color: Colors.black,
              ),
            ),
          ],
        ),
        content: Text(
          'This account does not have access to the Inventory app. '
          'Ask your administrator to grant at least the "Inventory: User" '
          'access right, then try again.',
          style: GoogleFonts.manrope(
            fontSize: 15,
            color: Colors.black87,
            height: 1.5,
          ),
        ),
        actions: [
          MoboButton.primary(
            label: 'OK',
            borderRadius: 14,
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
  }

  /// Displays a blocking dialog when required modules are missing.
  ///
  /// Prevents user from continuing until module requirements
  /// are resolved by system administrator.
  ///
  /// [context] Build context used to display dialog.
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
                fontWeight: FontWeight.bold,
                fontSize: 20,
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
            label: 'Back to Add Account',
            borderRadius: 14,
            onPressed: () {
              Navigator.of(context).pop();
            },
          ),
        ],
      ),
    );
  }

  /// Maps raw authentication and network errors into user-friendly messages.
  ///
  /// Handles:
  /// • Invalid credentials
  /// • Database not found
  /// • Network failures
  /// • SSL / certificate errors
  /// • Server errors
  ///
  /// Returns formatted error message string.
  String _mapError(dynamic error) {
    final errorStr = error.toString().toLowerCase();
    if (errorStr.contains('accessdenied') ||
        errorStr.contains('wrong login/password') ||
        errorStr.contains('invalid login') ||
        errorStr.contains('{code: 200') && errorStr.contains('accessdenied')) {
      return 'Incorrect username or password. Please check your login credentials.';
    } else if (errorStr.contains('html instead of json') ||
        errorStr.contains('formatexception')) {
      return 'Server configuration issue. This may not be an Odoo server or the URL is incorrect.';
    } else if (errorStr.contains('invalid login') ||
        errorStr.contains('wrong credentials')) {
      return 'Incorrect email or password. Please check your login credentials.';
    } else if (errorStr.contains('user not found') ||
        errorStr.contains('no such user')) {
      return 'User account not found. Please check your email address or contact your administrator.';
    } else if (errorStr.contains('database') &&
        errorStr.contains('not found')) {
      return 'Selected database is not available. Please choose a different database.';
    } else if (errorStr.contains('failed host lookup') ||
        errorStr.contains('nodename nor servname') ||
        errorStr.contains('no address associated')) {
      // Checked before the generic socket branch below. A DNS failure is a
      // SocketException, so it matched "socket" first and told the user to
      // check an internet connection that was working perfectly well — the
      // address is simply wrong.
      return 'Server not found. Please check the server address for typos.';
    } else if (errorStr.contains('connection refused')) {
      return 'Server is not responding. Please verify the server address and '
          'port, and that Odoo is running.';
    } else if (errorStr.contains('network') || errorStr.contains('socket')) {
      return 'Network connection failed. Please check your internet connection.';
    } else if (errorStr.contains('timeout')) {
      return 'Connection timed out. The server may be slow or unreachable.';
    } else if (errorStr.contains('unauthorized') || errorStr.contains('403')) {
      return 'Access denied. Your account may not have permission to access this database.';
    } else if (errorStr.contains('ssl') || errorStr.contains('certificate')) {
      return 'SSL connection failed. Try using HTTP instead of HTTPS.';
    } else if (errorStr.contains('server') || errorStr.contains('500')) {
      return 'Server error: ${briefOdooMessage(error)}';
    } else {
      return 'Login failed: ${briefOdooMessage(error)}';
    }
  }

  /// Builds the Add Account screen UI.
  ///
  /// Includes:
  /// • App branding header
  /// • Username and password input fields
  /// • Error message display
  /// • Add account action button
  /// • Loading indicator during authentication
  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      body: Stack(
        children: [
          Positioned.fill(
            child: Container(
              decoration: BoxDecoration(
                color: isDark ? Colors.grey[950] : Colors.grey[50],
                image: DecorationImage(
                  image: const AssetImage("assets/images/background.png"),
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
          SafeArea(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 40, bottom: 8),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Image.asset(
                        'assets/icons/delivery-icon.png',
                        fit: BoxFit.fitWidth,
                        height: 30,
                        width: 30,
                        errorBuilder: (context, error, stackTrace) {
                          return const Icon(
                            HugeIcons.strokeRoundedShippingTruck02,
                            color: Color(0xFFC03355),
                            size: 20,
                          );
                        },
                      ),
                      const SizedBox(width: 10),
                      const Text(
                        'mobo delivery',
                        style: TextStyle(
                          fontFamily: 'Yaro',
                          fontWeight: FontWeight.w400,
                          color: Colors.white,
                          fontSize: 24,
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, constraints) => SingleChildScrollView(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 48.0,
                        vertical: 24.0,
                      ),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          minHeight: constraints.maxHeight - 48,
                        ),
                        child: Center(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              Align(
                                alignment: Alignment.center,
                                child: Text(
                                  "Add Account",
                                  style: GoogleFonts.manrope(
                                    fontWeight: FontWeight.w600,
                                    color: Colors.white,
                                    fontSize: 25,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                'Enter your credentials to continue',
                                style: GoogleFonts.manrope(
                                  color: Colors.white70,
                                  fontSize: 14,
                                ),
                              ),
                              const SizedBox(height: 30),
                              Form(
                                key: _formKey,
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    _buildInputField(
                                      controller: _usernameController,
                                      label: "Username",
                                      icon: HugeIcons.strokeRoundedUser03,
                                    ),
                                    const SizedBox(height: 20),
                                    _buildInputField(
                                      controller: _passwordController,
                                      label: "Password",
                                      obscure: true,
                                      isPasswordField: true,
                                      icon: HugeIcons
                                          .strokeRoundedSquareLockPassword,
                                    ),
                                  ],
                                ),
                              ),
                              if (_errorMessage != null)
                                Padding(
                                  padding: const EdgeInsets.only(top: 8.0),
                                  child: Text(
                                    _errorMessage!,
                                    style: const TextStyle(color: Colors.white),
                                  ),
                                ),
                              const SizedBox(height: 30),
                              LoginButton(
                                text: 'Add Account',
                                isLoading: _isLoading,
                                loadingWidget: const LoadingWidget(
                                  color: Colors.white,
                                  size: 26,
                                  variant: LoadingVariant.staggeredDots,
                                ),
                                onPressed: _isLoading ? null : _addAccount,
                              ),
                              const SizedBox(height: 16),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),

          // Last in the Stack so it paints above the scrolling form.
          // Placed earlier, it was covered by the SingleChildScrollView,
          // which swallowed every tap — visible, but impossible to press.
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
                      color: _isLoading ? Colors.white54 : Colors.white,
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

  /// Builds reusable styled text input field.
  ///
  /// Supports:
  /// • Password visibility toggle
  /// • Field validation
  /// • Icon prefix support
  /// • Custom label and controller
  ///
  /// [controller] Text editing controller for field input
  /// [label] Field hint and validation label
  /// [obscure] Whether text should be hidden
  /// [icon] Optional prefix icon
  /// [isPasswordField] Enables password visibility toggle
  Widget _buildInputField({
    required TextEditingController controller,
    required String label,
    bool obscure = false,
    IconData? icon,
    bool isPasswordField = false,
  }) {
    return TextFormField(
      controller: controller,
      cursorColor: Colors.black,
      obscureText: isPasswordField ? !_isPasswordVisible : obscure,
      validator: (value) {
        if (value == null || value.isEmpty) return '$label is required';
        return null;
      },
      style: const TextStyle(color: Colors.black),
      decoration: InputDecoration(
        hintText: label,
        hintStyle: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w400,
          color: Colors.black.withOpacity(0.4),
        ),
        prefixIcon: icon != null ? Icon(icon, color: Colors.black26) : null,
        suffixIcon: isPasswordField
            ? IconButton(
                icon: Icon(
                  _isPasswordVisible
                      ? HugeIcons.strokeRoundedView
                      : HugeIcons.strokeRoundedViewOff,
                  color: _isPasswordVisible ? Colors.black26 : Colors.black54,
                ),
                onPressed: () =>
                    setState(() => _isPasswordVisible = !_isPasswordVisible),
              )
            : null,
        filled: true,
        fillColor: Colors.grey.shade100,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 14,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
        errorStyle: const TextStyle(
          color: Colors.white,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }
}
