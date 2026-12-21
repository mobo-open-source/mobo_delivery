import 'dart:async';
import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:hugeicons/hugeicons.dart';
import 'package:odoo_delivery_app/LoginPage/views/reset_password.dart';
import 'package:odoo_delivery_app/LoginPage/views/totp_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../Dashboard/screens/dashboard/pages/dashboard.dart';
import '../../Dashboard/services/storage_service.dart';
import '../../core/company/session/company_session_manager.dart';
import '../../core/security/self_signed.dart';
import '../../core/session/database_expiry.dart';
import '../../shared/utils/globals.dart';
import '../widgets/login_button.dart';
import '../services/app_install_check.dart';
import '../services/auth_service.dart';
import '../services/odoo_server_database.dart';
import '../services/storage_service.dart';
import '../../shared/utils/odoo_version.dart';

/// Login screen where users enter username + password after selecting server/database.
///
/// Features:
/// • Biometric authentication support (if previously enabled)
/// • Secure credential input with visibility toggle
/// • URL history saving for quick re-login
/// • Odoo-specific login via CompanySessionManager
/// • 2FA/TOTP redirection when required
/// • Friendly error messages for common failure cases
/// • Motion reduction / accessibility support
/// • Module check (Inventory required for delivery app)
class CredentialsPage extends StatefulWidget {
  final String protocol;
  final String url;
  final String database;

  /// The server hides its database list (`list_db = False`) but picks its own
  /// database: [database] is empty and the sign-in learns the name.
  final bool serverPicksDatabase;

  const CredentialsPage({
    Key? key,
    required this.protocol,
    required this.url,
    required this.database,
    this.serverPicksDatabase = false,
  }) : super(key: key);

  @override
  State<CredentialsPage> createState() => _CredentialsPageState();
}

class _CredentialsPageState extends State<CredentialsPage> {
  final _formKey = GlobalKey<FormState>();
  final TextEditingController _usernameController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();
  bool _isLoading = false;
  bool _isPasswordVisible = false;

  final FocusNode _usernameFocusNode = FocusNode();
  final FocusNode _passwordFocusNode = FocusNode();

  final _storageService = StorageService();
  final _dashboardStorageService = DashboardStorageService();
  String? _errorMessage;

  /// [CredentialsPage.database], or the name the sign-in learnt for a
  /// [CredentialsPage.serverPicksDatabase] server.
  late String _database = widget.database;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _usernameFocusNode.requestFocus();
    });
  }

  @override
  void dispose() {
    _usernameController.dispose();
    _passwordController.dispose();
    _usernameFocusNode.dispose();
    _passwordFocusNode.dispose();
    super.dispose();
  }

  /// Saves the server + credentials to history (most recent first).
  ///
  /// Removes any previous entry for the same server/protocol before adding new one.
  Future<void> _saveUrlHistoryWithProtocol(
    String protocol,
    String url,
    String database,
    String username,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    List<String> history = prefs.getStringList('urlHistory') ?? [];

    final entry = {
      'protocol': protocol,
      'url': url,
      'db': database,
      'username': username,
    };

    history.removeWhere((e) {
      final d = jsonDecode(e);
      return d['url'] == url && d['protocol'] == protocol;
    });

    history.insert(0, jsonEncode(entry));
    await prefs.setStringList('urlHistory', history);
  }

  /// Shows dialog informing user they are a portal user and cannot access this app.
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
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppStyle.primaryColor,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                padding: const EdgeInsets.symmetric(vertical: 14),
                elevation: 0,
              ),
              onPressed: () {
                Navigator.of(context).pop();
                Navigator.pushNamedAndRemoveUntil(
                  context,
                  '/login',
                  (route) => false,
                );
              },
              child: Text(
                'Back to Login',
                style: GoogleFonts.manrope(
                  fontWeight: FontWeight.bold,
                  fontSize: 15,
                ),
              ),
            ),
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
                fontWeight: FontWeight.w600,
                fontSize: 18,
                color: Colors.black,
              ),
            ),
          ],
        ),
        content: Text(
          'Your account does not have access to the Inventory app. '
          'Ask your administrator to grant at least the "Inventory: User" '
          'access right, then try again.',
          style: GoogleFonts.manrope(
            fontSize: 15,
            color: Colors.black87,
            height: 1.5,
          ),
        ),
        actions: [
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppStyle.primaryColor,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                padding: const EdgeInsets.symmetric(vertical: 14),
                elevation: 0,
              ),
              onPressed: () {
                Navigator.of(context).pop();
                Navigator.pushNamedAndRemoveUntil(
                  context,
                  '/login',
                  (route) => false,
                );
              },
              child: Text(
                'Back to Login',
                style: GoogleFonts.manrope(
                  fontWeight: FontWeight.bold,
                  fontSize: 15,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Shows dialog informing user that the "Inventory" module is missing.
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
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppStyle.primaryColor,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                padding: const EdgeInsets.symmetric(vertical: 14),
                elevation: 0,
              ),
              onPressed: () {
                Navigator.of(context).pop();
                Navigator.pushNamedAndRemoveUntil(
                  context,
                  '/login',
                  (route) => false,
                );
              },
              child: Text(
                'Back to Login',
                style: GoogleFonts.manrope(
                  fontWeight: FontWeight.bold,
                  fontSize: 15,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Main login flow:
  /// 1. Validate form
  /// 2. Call Odoo login via CompanySessionManager
  /// 3. Save session + credentials
  /// 4. Check required modules
  /// 6. Navigate to Dashboard or show error / 2FA screen
  ///
  /// Module access is checked before anything is saved, so a rejected
  /// sign-in leaves no session, URL history or saved password behind.
  Future<void> _login() async {
    String baseUrl = widget.url.trim();

    if (baseUrl.startsWith("http://") || baseUrl.startsWith("https://")) {
      baseUrl = baseUrl.replaceFirst(RegExp(r'^https?://'), '');
    }

    if (!(_formKey.currentState?.validate() ?? false)) return;
    if (widget.database == null) {
      setState(() => _errorMessage = 'Please select a database.');
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      // A server that hides its database list names the database it picks
      // only to a signed-in user. Its login-form session is kept as the
      // app's sign-in, so the account shows once in Odoo's Devices list.
      String? signedInSessionId;
      if (widget.serverPicksDatabase && _database.isEmpty) {
        final signedIn = await OdooServerDatabase.signInOnServerDatabase(
          serverUrl: widget.protocol + baseUrl,
          login: _usernameController.text.trim(),
          password: _passwordController.text.trim(),
          client: ioClient,
        );
        _database = signedIn.database;
        signedInSessionId = signedIn.sessionId;
      }

      final success = await CompanySessionManager.loginAndSaveSession(
        serverUrl: widget.protocol + baseUrl,
        database: _database,
        userLogin: _usernameController.text.trim(),
        password: _passwordController.text.trim(),
        session_Id: signedInSessionId,
      ).timeout(const Duration(seconds: 20));

      if (!success) {
        return;
      }
      final session = await CompanySessionManager.getCurrentSession();
      if (session != null) {
        if (session.isPortal) {
          if (mounted) showPortalUserDialog(context);
          return;
        }

        final access = await AppInstallCheck().evaluateAccess();
        if (access != AccessCheckStatus.ok) {
          await CompanySessionManager.clearSessionData();
          if (mounted) {
            if (access == AccessCheckStatus.noInventoryAccess) {
              showInventoryAccessDialog(context);
            } else {
              showModuleMissingDialog(context);
            }
          }
          return;
        }

        await _storageService.saveSession(session);
        await _storageService.saveLoginState(
          isLoggedIn: true,
          database: _database,
          url: widget.protocol + baseUrl,
        );

        await _saveUrlHistoryWithProtocol(
          widget.protocol,
          widget.url,
          _database,
          _usernameController.text.trim(),
        );

        String profileImage = '';
        if (session.userId != null) {
          try {
            final res = await CompanySessionManager.callKwWithCompany({
              'model': 'res.users',
              'method': 'read',
              'args': [
                [session.userId],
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

        await _dashboardStorageService.saveAccount({
          'userName': session.userName,
          'userLogin': session.userLogin,
          'userId': session.userId,
          'sessionId': session.sessionId,
          'serverVersion': session.serverVersion,
          'userLang': session.userLang,
          'partnerId': session.partnerId,
          'userTimezone': session.userTimezone,
          'companyId': session.companyId,
          'companyName': session.companyName,
          'isSystem': session.isSystem,
          'allowedCompanyIds': session.allowedCompanyIds,
          'url': widget.protocol + baseUrl,
          'database': _database,
          'password': _passwordController.text.trim(),
          'image': profileImage,
        });

        if (mounted) {
          Navigator.pushReplacement(
            context,
            PageRouteBuilder(
              pageBuilder: (context, animation, secondaryAnimation) =>
                  const Dashboard(),
              transitionDuration: const Duration(milliseconds: 300),
              reverseTransitionDuration: const Duration(milliseconds: 300),
              transitionsBuilder:
                  (context, animation, secondaryAnimation, child) {
                    return FadeTransition(opacity: animation, child: child);
                  },
            ),
          );
        }
      } else {
        setState(() => _errorMessage = 'Authentication failed.');
      }
    } catch (e) {
      if (e is TwoFactorRequiredException ||
          e is ServerDatabaseTwoFactorRequired) {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => TotpPage(
              serverUrl: widget.protocol + widget.url,
              // Empty for a server that picks its own database: the code page
              // signs in through the login form, which needs none.
              database: _database,
              username: _usernameController.text.trim(),
              password: _passwordController.text.trim(),
              protocol: widget.protocol,
            ),
          ),
        );
      } else if (e is DatabaseExpiredException) {
        // Returned to the database screen rather than shown here: the only
        // useful next step is choosing a different database, and that choice
        // lives on the previous screen.
        Navigator.of(context).pop(DatabaseExpiredException.message);
      } else if (e is ServerDatabaseSignInException) {
        setState(() => _errorMessage = e.message);
      } else {
        setState(() => _errorMessage = _formatLoginError(e));
      }
    } finally {
      setState(() => _isLoading = false);
    }
  }

  /// Converts raw error objects/strings into user-friendly messages
  String _formatLoginError(dynamic error) {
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
    } else if (errorStr.contains('server') || errorStr.contains('500')) {
      return 'Server error occurred. Please try again later or contact your administrator.';
    } else if (errorStr.contains('ssl') || errorStr.contains('certificate')) {
      return 'SSL connection failed. Try using HTTP instead of HTTPS.';
    } else if (errorStr.contains('null')) {
      return '';
    } else {
      return 'Login failed. Please check your credentials and server settings.';
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    String baseUrl = widget.url.trim();

    if (baseUrl.startsWith("http://") || baseUrl.startsWith("https://")) {
      baseUrl = baseUrl.replaceFirst(RegExp(r'^https?://'), '');
    }

    return Scaffold(
      body: Stack(
        children: [
          Positioned.fill(
            child: Container(
              decoration: BoxDecoration(
                color: isDark ? Colors.grey[950] : Colors.grey[50],
                image: DecorationImage(
                  image: AssetImage("assets/images/background.png"),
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

          LayoutBuilder(
            builder: (context, viewportConstraints) {
              return SafeArea(
                bottom: false,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: 24.0),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight:
                          viewportConstraints.maxHeight -
                          MediaQuery.of(context).viewPadding.top,
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 16, bottom: 28),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Image.asset(
                                'assets/icons/delivery-icon.png',
                                fit: BoxFit.fitWidth,
                                height: 30,
                                width: 30,
                                errorBuilder: (context, error, stackTrace) {
                                  return Icon(
                                    HugeIcons.strokeRoundedShippingTruck02,
                                    color: Color(0xFFC03355),
                                    size: 20,
                                  );
                                },
                              ),
                              SizedBox(width: 10),
                              Text(
                                'mobo delivery',
                                style: const TextStyle(
                                  fontFamily: 'Yaro',
                                  fontWeight: FontWeight.w400,
                                  color: Colors.white,
                                  fontSize: 24,
                                ),
                              ),
                            ],
                          ),
                        ),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 400),
                          child: Form(
                            key: _formKey,
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  'Sign In',
                                  style: GoogleFonts.manrope(
                                    fontWeight: FontWeight.w600,
                                    color: Colors.white,
                                    fontSize: 20,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  'use proper information to continue',
                                  style: GoogleFonts.manrope(
                                    color: Colors.white70,
                                    fontSize: 14,
                                    fontWeight: FontWeight.w400,
                                  ),
                                ),
                                const SizedBox(height: 30),
                                _buildInputField(
                                  controller: _usernameController,
                                  label: "Email",
                                  icon: HugeIcons.strokeRoundedUser03,
                                  focusNode: _usernameFocusNode,
                                  textInputAction: TextInputAction.next,
                                  onFieldSubmitted: (_) {
                                    FocusScope.of(
                                      context,
                                    ).requestFocus(_passwordFocusNode);
                                  },
                                ),
                                const SizedBox(height: 20),
                                _buildInputField(
                                  controller: _passwordController,
                                  label: "Password",
                                  obscure: true,
                                  icon:
                                      HugeIcons.strokeRoundedSquareLockPassword,
                                  isPasswordField: true,
                                  focusNode: _passwordFocusNode,
                                  textInputAction: TextInputAction.done,
                                  onFieldSubmitted: (_) {
                                    _passwordFocusNode.unfocus();
                                  },
                                ),
                                const SizedBox(height: 10),
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: TextButton(
                                    onPressed: () {
                                      Navigator.push(
                                        context,
                                        PageRouteBuilder(
                                          pageBuilder:
                                              (
                                                context,
                                                animation,
                                                secondaryAnimation,
                                              ) => ResetPasswordScreen(
                                                url: widget.protocol + baseUrl,
                                                database: widget.database,
                                              ),
                                          transitionDuration: const Duration(
                                            milliseconds: 300,
                                          ),
                                          reverseTransitionDuration:
                                              const Duration(milliseconds: 300),
                                          transitionsBuilder:
                                              (
                                                context,
                                                animation,
                                                secondaryAnimation,
                                                child,
                                              ) {
                                                return FadeTransition(
                                                  opacity: animation,
                                                  child: child,
                                                );
                                              },
                                        ),
                                      );
                                    },
                                    style: TextButton.styleFrom(
                                      foregroundColor: Colors.white,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 4,
                                      ),
                                      minimumSize: Size.zero,
                                      tapTargetSize:
                                          MaterialTapTargetSize.shrinkWrap,
                                    ),
                                    child: Text(
                                      'Forgot Password?',
                                      style: GoogleFonts.manrope(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w500,
                                        color: Colors.white70,
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 20),
                                if (_errorMessage != null) ...[
                                  Padding(
                                    padding: const EdgeInsets.all(8.0),
                                    child: Text(
                                      _errorMessage!,
                                      style: GoogleFonts.manrope(
                                        color: Colors.white,
                                      ),
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 20),
                                LoginButton(
                                  text: 'Sign In',
                                  isLoading: _isLoading,
                                  loadingWidget: Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      Text(
                                        'Signing In',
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
                                  onPressed: _isLoading ? null : _login,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),

          // Last in the Stack so it paints above the scroll view.
          // Sitting before it, the back button was covered by the
          // SingleChildScrollView, which swallowed every tap — visible,
          // but impossible to press.
          Positioned(
            top: 0,
            left: 0,
            child: SafeArea(
              bottom: false,
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  // Always enabled, matching mobo_sales. Gating it on the
                  // loading flag left the user with no way back whenever a
                  // request was slow or stuck, which read as a dead button.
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

  /// Builds a styled text input field with icon, validation, and password toggle support
  Widget _buildInputField({
    required TextEditingController controller,
    required String label,
    bool obscure = false,
    IconData? icon,
    Function(String)? onChanged,
    bool isPasswordField = false,
    FocusNode? focusNode,
    TextInputAction? textInputAction,
    Function(String)? onFieldSubmitted,
  }) {
    return AutofillGroup(
      child: TextFormField(
        controller: controller,
        cursorColor: Colors.black,
        focusNode: focusNode,
        textInputAction: textInputAction,
        obscureText: isPasswordField ? !_isPasswordVisible : obscure,
        onChanged: onChanged,
        onFieldSubmitted: onFieldSubmitted,
        validator: (value) {
          if (value == null || value.isEmpty) {
            return '$label is required';
          }
          return null;
        },
        autofillHints: isPasswordField
            ? const [AutofillHints.password]
            : const [AutofillHints.username],
        style: GoogleFonts.manrope(color: Colors.black),
        decoration: InputDecoration(
          hintText: label,
          hintStyle: GoogleFonts.manrope(
            fontSize: 14,
            fontWeight: FontWeight.w400,
            color: Colors.black.withOpacity(.4),
          ),
          prefixIcon: icon != null
              ? Icon(icon, color: Colors.black54, size: 18)
              : null,
          suffixIcon: isPasswordField
              ? IconButton(
                  icon: Icon(
                    _isPasswordVisible
                        ? HugeIcons.strokeRoundedView
                        : HugeIcons.strokeRoundedViewOff,
                    color: _isPasswordVisible ? Colors.black26 : Colors.black45,
                    size: 20,
                  ),
                  onPressed: () {
                    setState(() {
                      _isPasswordVisible = !_isPasswordVisible;
                    });
                  },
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
          errorStyle: GoogleFonts.manrope(
            color: Colors.white,
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
    );
  }
}
