import 'dart:async';
import 'dart:convert';
import 'package:dropdown_button2/dropdown_button2.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:hugeicons/hugeicons.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../core/security/self_signed.dart';
import '../widgets/login_button.dart';
import '../services/network_service.dart';
import '../services/odoo_database_discovery.dart';
import '../services/odoo_server_database.dart';

import 'credential_page.dart';

/// First step of the login flow: Server URL + Database selection screen.
///
/// Users enter the Odoo server address (with protocol http/https selector)
/// and get auto-suggested databases via API call (/web/database/list). A server
/// that hides its list and settles on no database gets Odoo's own message.
///
/// Features:
/// • URL history autocomplete from SharedPreferences
/// • Protocol auto-detection + fallback (tries both http/https when needed)
/// • Debounced network calls to avoid spamming requests
/// • User-friendly error messages for common connection issues
/// • Smooth navigation to CredentialsPage (username/password) on success
class LoginScreen extends StatefulWidget {
  final NetworkService networkService;
  LoginScreen({Key? key, NetworkService? networkService})
    : networkService = networkService ?? NetworkService(),
      super(key: key);

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final TextEditingController _urlController = TextEditingController();
  final FocusNode _urlFocusNode = FocusNode();

  String selectedProtocol = 'https://';
  List<String> _databases = [];
  String? _selectedDatabase;
  bool _isLoading = false;
  String? _errorMessage;
  Timer? _debounce;

  /// Counts the lookups, and the edits that outdate one. The address is looked
  /// up while it is being typed, and the lookup of a half-typed one can fail
  /// long after the full address was found: only the latest may report.
  int _serverCheck = 0;

  /// The address as of its last edit. The field reports every move of the
  /// cursor too, and that is no edit.
  String _lastAddress = '';

  final _formKey = GlobalKey<FormState>();
  bool showError = false;
  List<String> _urlSuggestions = [];
  Map<String, Map<String, String>> _urlHistory = {};
  String? _workingProtocol;
  late final NetworkService networkService;

  /// The server hides its database list (`list_db = False`) but picks its own
  /// database (`db_name` / `dbfilter`): there is nothing to choose, and the
  /// sign-in learns the name.
  bool _serverPicksDatabase = false;

  /// The server hides its database list and the database is settled without
  /// the user: its own ([_serverPicksDatabase], or a detected name) or the one
  /// last signed into on it. The database field stays hidden then.
  bool _databaseSettled = false;
  bool _suppressUrlChange = false;

  @override
  void initState() {
    super.initState();
    networkService = widget.networkService;

    if (_selectedDatabase != null && !_databases.contains(_selectedDatabase)) {
      _selectedDatabase = null;
    }
    _urlController.addListener(_onUrlChanged);
    _loadUrlHistory();
  }

  /// Loads saved server URLs and credentials from SharedPreferences.
  ///
  /// Populates autocomplete suggestions and a history map that can pre-fill
  /// database name (and potentially credentials in later steps).
  Future<void> _loadUrlHistory() async {
    final prefs = await SharedPreferences.getInstance();
    final urls = prefs.getStringList('urlHistory') ?? [];

    _urlSuggestions.clear();
    _urlHistory.clear();

    for (String entry in urls) {
      try {
        final decoded = jsonDecode(entry);
        final url = decoded['url'] ?? '';
        final protocol = decoded['protocol'] ?? 'https://';
        final fullUrl = '$protocol$url';

        _urlSuggestions.add(fullUrl);

        _urlHistory[fullUrl] = {
          'db': decoded['db'] ?? '',
          'username': decoded['username'] ?? '',
        };
      } catch (_) {
        if (entry.isNotEmpty) {
          _urlSuggestions.add(entry);
          _urlHistory[entry] = {'db': '', 'username': ''};
        }
      }
    }

    _urlSuggestions = _urlSuggestions.toSet().toList();

    if (mounted) setState(() {});
  }

  /// Drops what was found for the previous address, and outdates a lookup that
  /// is still running. An edit takes effect at once: Next can't go on with the
  /// server that was found before it.
  void _addressEdited() {
    _debounce?.cancel();
    _serverCheck++;
    _lastAddress = _urlController.text;
    setState(() {
      _isLoading = _lastAddress.trim().isNotEmpty;
      showError = false;
      _errorMessage = null;
      _databases = [];
      _selectedDatabase = null;
      _workingProtocol = null;
      _serverPicksDatabase = false;
      _databaseSettled = false;
    });
  }

  /// Debounced listener that triggers database fetch when URL input changes.
  ///
  /// Waits ~1s after typing stops before making network request to avoid
  /// excessive calls during rapid typing. Immediately clears error state.
  void _onUrlChanged() {
    if (_suppressUrlChange || _urlController.text == _lastAddress) return;
    _addressEdited();
    if (_lastAddress.trim().isEmpty) return;
    _debounce = Timer(const Duration(seconds: 1), _fetchDatabaseList);
  }

  /// Fetches available Odoo databases from the provided server URL.
  ///
  /// Tries detected protocol first, then falls back to the opposite (http ↔ https).
  /// On success: populates database list or settles on a database.
  /// On failure: shows friendly error message.
  /// Resolves the database of a server that will not list its databases.
  ///
  /// Mirrors mobo_sales: when `/web/database/list` is disabled or empty, the
  /// database is discovered from the server itself. Offering a free-text box
  /// instead accepted any value and only failed later at sign-in, which is
  /// what sent testers back to the login page with no explanation.
  ///
  /// This and the two methods below return true as well once [outdated]: the
  /// lookup that replaced this one sets the form.
  Future<bool> _resolveDefaultDatabase(
    String baseUrl,
    String protocol,
    bool Function() outdated,
  ) async {
    try {
      final defaultDb = await OdooDatabaseDiscovery.getDefaultDatabase(
        baseUrl,
      ).timeout(const Duration(seconds: 15));
      if (outdated()) return true;
      if (defaultDb == null || defaultDb.isEmpty) return false;
      setState(() {
        _workingProtocol = protocol;
        _databases = [defaultDb];
        _selectedDatabase = defaultDb;
        _databaseSettled = true;
        _errorMessage = null;
        showError = false;
      });
      return true;
    } catch (_) {
      return outdated();
    }
  }

  /// Switches to [_serverPicksDatabase] when the server at [baseUrl], whose
  /// list is hidden, picks its own database. Returns whether it did.
  Future<bool> _useServerPickedDatabase(
    String baseUrl,
    String protocol,
    bool Function() outdated,
  ) async {
    // Checked over the same client the sign-in itself uses, so this mode is
    // only offered where that sign-in can go through.
    final picksDatabase = await OdooServerDatabase.serverPicksDatabase(
      baseUrl,
      client: ioClient,
    ).timeout(const Duration(seconds: 15), onTimeout: () => false);
    if (outdated()) return true;
    if (!picksDatabase) return false;
    setState(() {
      _workingProtocol = protocol;
      _databases = [];
      _selectedDatabase = null;
      _serverPicksDatabase = true;
      _databaseSettled = true;
      _errorMessage = null;
      showError = false;
    });
    return true;
  }

  /// Settles on the database last signed into on [baseUrl]'s server, as a
  /// browser falls back to the one in its session cookie. Only for a server
  /// that hides its list and picks no database itself. Returns whether there
  /// was one.
  Future<bool> _useRememberedDatabase(
    String baseUrl,
    String protocol,
    bool Function() outdated,
  ) async {
    final remembered = await OdooServerDatabase.rememberedDatabase(baseUrl);
    if (outdated()) return true;
    if (remembered == null) return false;
    setState(() {
      _workingProtocol = protocol;
      _databases = [remembered];
      _selectedDatabase = remembered;
      _serverPicksDatabase = false;
      _databaseSettled = true;
      _errorMessage = null;
      showError = false;
    });
    return true;
  }

  Future<void> _fetchDatabaseList() async {
    final check = ++_serverCheck;
    bool outdated() => !mounted || check != _serverCheck;

    try {
      setState(() {
        _isLoading = true;
        _databases = [];
        _selectedDatabase = null;
        _errorMessage = null;
        _workingProtocol = null;
        _serverPicksDatabase = false;
        _databaseSettled = false;
      });

      String rawUrl = _urlController.text.trim();

      final match = RegExp(
        r'^(https?://)',
        caseSensitive: false,
      ).firstMatch(rawUrl);

      final String host = match != null
          ? rawUrl.substring(match.group(0)!.length)
          : rawUrl;
      final List<String> protocolsToTry = [selectedProtocol];

      bool success = false;
      dynamic lastError;

      for (String protocol in protocolsToTry) {
        try {
          final listing = await widget.networkService.fetchDatabaseList(
            '$protocol$host',
          );
          if (outdated()) return;

          if (listing.databases.isNotEmpty) {
            setState(() {
              _databases = listing.databases;
              _workingProtocol = protocol;
              _errorMessage = null;
              showError = false;
              if (listing.databases.length == 1) {
                _selectedDatabase = listing.databases.first;
              }
            });
            success = true;
            break;
          }

          // Odoo answered but will not list. Discover the database from the
          // server itself first.
          success = await _resolveDefaultDatabase(
            '$protocol$host',
            protocol,
            outdated,
          );
          if (success) break;

          // Nothing to choose when the server settles on a database itself,
          // or when one was signed into on it before.
          success =
              await _useServerPickedDatabase(
                '$protocol$host',
                protocol,
                outdated,
              ) ||
              await _useRememberedDatabase(
                '$protocol$host',
                protocol,
                outdated,
              );
          if (success) break;

          if (listing.listingDisabled) {
            setState(() {
              _workingProtocol = protocol;
              _databases = [];
              _selectedDatabase = null;
              // Odoo's own words for a hidden list with no database it picks.
              _errorMessage =
                  'The database manager has been disabled by the administrator';
              showError = true;
            });
            success = true;
            break;
          }

          lastError = Exception('No databases found on this server.');
        } on NotAnOdooServerException catch (error) {
          if (outdated()) return;
          // Nothing confirmed this address is an Odoo server, so it is far
          // more likely to be a typo.
          lastError = error.reason;
          // An answer that is not JSON (a proxy blocking `/web/database/*`)
          // still came from a server, and Odoo's own login page confirms it.
          if (error.reason is FormatException) {
            success =
                await _useServerPickedDatabase(
                  '$protocol$host',
                  protocol,
                  outdated,
                ) ||
                await _useRememberedDatabase(
                  '$protocol$host',
                  protocol,
                  outdated,
                );
            if (success) break;
          }
        } catch (error) {
          if (outdated()) return;
          lastError = error;
        }
      }

      if (!success) {
        setState(() {
          _databases = [];
          showError = true;
          _selectedDatabase = null;
          _workingProtocol = null;
          _errorMessage = _formatLoginError(lastError);
        });
      }
    } catch (error) {
      if (outdated()) return;
      setState(() {
        _errorMessage = _formatLoginError(error);
        _databases = [];
        showError = true;
        _selectedDatabase = null;
      });
    } finally {
      if (!outdated()) {
        setState(() {
          _isLoading = false;
        });
      }
    }
  }

  /// Maps various network/connection/auth errors to user-friendly messages.
  ///
  /// Covers common Odoo connection issues, SSL problems, timeouts,
  /// and generic network failures.
  String _formatLoginError(dynamic error) {
    final errorStr = error.toString().toLowerCase();
    // First: the text of a TLS failure can fit a branch below that blames the
    // network or the server.
    if (errorStr.contains('handshakeexception') ||
        errorStr.contains('certificateexception') ||
        errorStr.contains('tlsexception')) {
      return 'Secure connection failed. The server may not support HTTPS or has an invalid SSL certificate. Try switching to HTTP or contact your administrator.';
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
    } else {
      return 'Network error occurred. Please check your internet connection and server URL';
    }
  }

  @override
  void dispose() {
    _urlController.dispose();
    _urlFocusNode.dispose();
    _debounce?.cancel();
    super.dispose();
  }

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
              return Column(
                children: [
                  SafeArea(
                    bottom: false,
                    child: Padding(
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
                  ),
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 24.0,
                        vertical: 24.0,
                      ),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          minHeight: viewportConstraints.maxHeight - 180,
                        ),
                        child: Center(
                          child: ConstrainedBox(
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
                                    'Enter your credentials to continue',
                                    style: GoogleFonts.manrope(
                                      color: Colors.white70,
                                      fontSize: 15,
                                      fontWeight: FontWeight.w400,
                                    ),
                                  ),
                                  const SizedBox(height: 40),
                                  _buildInputField(
                                    controller: _urlController,
                                    label: 'Server address',
                                  ),
                                  const SizedBox(height: 16),
                                  if (!_databaseSettled &&
                                      _databases.isNotEmpty)
                                    _buildDropdown(),
                                  // Only while the error is on screen. Tied
                                  // to the database field instead, it padded
                                  // the normal layout too, pushing the button
                                  // down when there was nothing to separate.
                                  if (showError && _errorMessage != null)
                                    const SizedBox(height: 16),
                                  _LoginErrorDisplay(
                                    error: showError ? _errorMessage : null,
                                  ),
                                  const SizedBox(height: 24),
                                  LoginButton(
                                    text: 'Next',
                                    onPressed:
                                        (_isLoading ||
                                            (!_serverPicksDatabase &&
                                                (_databases.isEmpty ||
                                                    _selectedDatabase == null)))
                                        ? null
                                        : () {
                                            setState(() {
                                              showError = true;
                                            });
                                            if (_errorMessage == null) {
                                              if (_formKey.currentState!
                                                  .validate()) {
                                                var url = _urlController.text
                                                    .trim();
                                                url = url.replaceFirst(
                                                  RegExp(r'^https?://'),
                                                  '',
                                                );
                                                String finalDb =
                                                    _selectedDatabase ?? '';
                                                final serverPicksDatabase =
                                                    _serverPicksDatabase;
                                                if (finalDb.isEmpty &&
                                                    !serverPicksDatabase) {
                                                  setState(
                                                    () => _errorMessage =
                                                        "Please select a database",
                                                  );
                                                  return;
                                                }
                                                if (_urlHistory.containsKey(
                                                  url,
                                                )) {
                                                  final entry =
                                                      _urlHistory[url]!;

                                                  if (_selectedDatabase ==
                                                          null ||
                                                      _selectedDatabase!
                                                          .isEmpty) {
                                                    finalDb = entry['db'] ?? "";
                                                  }
                                                }
                                                // Awaited for a result: the
                                                // credentials page sends the
                                                // expiry message back here so
                                                // it lands beside the database
                                                // that caused it, where the
                                                // user can pick another.
                                                Navigator.push<String>(
                                                  context,
                                                  PageRouteBuilder(
                                                    pageBuilder:
                                                        (
                                                          context,
                                                          animation,
                                                          secondaryAnimation,
                                                        ) => CredentialsPage(
                                                          protocol:
                                                              _workingProtocol ??
                                                              selectedProtocol,
                                                          url: url,
                                                          database: finalDb,
                                                          serverPicksDatabase:
                                                              serverPicksDatabase,
                                                        ),
                                                    transitionDuration:
                                                        const Duration(
                                                          milliseconds: 300,
                                                        ),
                                                    reverseTransitionDuration:
                                                        const Duration(
                                                          milliseconds: 300,
                                                        ),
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
                                                ).then((returnedError) {
                                                  if (!mounted ||
                                                      returnedError == null ||
                                                      returnedError.isEmpty) {
                                                    return;
                                                  }
                                                  setState(() {
                                                    _errorMessage =
                                                        returnedError;
                                                    showError = true;
                                                  });
                                                });
                                              }
                                            }
                                          },
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  /// Server URL input with:
  /// • Built-in protocol selector (http/https)
  /// • Autocomplete from previous successful logins
  /// • Loading indicator during network check
  Widget _buildInputField({
    required TextEditingController controller,
    required String label,
    bool obscure = false,
    Function(String)? onChanged,
  }) {
    return RawAutocomplete<String>(
      key: ValueKey(selectedProtocol),
      textEditingController: controller,
      focusNode: _urlFocusNode,
      optionsBuilder: (TextEditingValue textEditingValue) {
        final input = textEditingValue.text.trim().toLowerCase();
        return _urlSuggestions
            .where((url) => url.toLowerCase().contains(input))
            .toList();
      },
      onSelected: (String selection) async {
        String hostOnly = selection;
        final match = RegExp(
          r'^(https?://)',
          caseSensitive: false,
        ).firstMatch(selection);
        if (match != null) {
          selectedProtocol = match.group(1)!.toLowerCase();
          hostOnly = selection.substring(match.group(0)!.length);
        }

        _suppressUrlChange = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          controller.value = TextEditingValue(
            text: hostOnly,
            selection: TextSelection.collapsed(offset: hostOnly.length),
          );
          _lastAddress = hostOnly;
          _urlFocusNode.unfocus();
          _suppressUrlChange = false;
        });

        // Looked up at once, also while another address is being looked up.
        _addressEdited();
        final lookup = _fetchDatabaseList();
        final check = _serverCheck;
        await lookup;
        // Not once the user has moved on to another address or protocol.
        if (!mounted || check != _serverCheck) return;

        if (_urlHistory.containsKey(selection)) {
          final entry = _urlHistory[selection]!;
          if (_databases.contains(entry['db'])) {
            setState(() {
              _selectedDatabase = entry['db'];
            });
          }
        }
      },
      fieldViewBuilder:
          (context, fieldController, focusNode, onFieldSubmitted) {
            return TextFormField(
              controller: fieldController,
              cursorColor: Colors.black,
              focusNode: focusNode,
              obscureText: obscure,
              validator: (value) {
                if (value == null || value.isEmpty) {
                  return '$label is required';
                }
                return null;
              },
              onChanged: (value) {
                final match = RegExp(
                  r'^(https?://)',
                  caseSensitive: false,
                ).firstMatch(value);
                if (match != null) {
                  final detected = match.group(1)!.toLowerCase();
                  final hostOnly = value.substring(match.group(0)!.length);
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (!mounted) return;
                    fieldController.value = TextEditingValue(
                      text: hostOnly,
                      selection: TextSelection.collapsed(
                        offset: hostOnly.length,
                      ),
                    );
                    if (selectedProtocol != detected) {
                      setState(() => selectedProtocol = detected);
                    }
                  });
                  onChanged?.call(hostOnly);
                  return;
                }
                onChanged?.call(value);
              },
              style: GoogleFonts.manrope(
                color: Colors.black,
                fontSize: 14,
                fontWeight: FontWeight.w500,
              ),
              decoration: InputDecoration(
                hintText: "Enter Server address",
                hintStyle: GoogleFonts.manrope(
                  fontSize: 14,
                  fontWeight: FontWeight.w400,
                  color: Colors.black.withOpacity(.4),
                ),
                prefixIcon: Padding(
                  padding: const EdgeInsets.only(left: 10, right: 4),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          HugeIcons.strokeRoundedServerStack01,
                          size: 20,
                          color: Colors.black54,
                        ),
                        SizedBox(width: 6),
                        DropdownButtonHideUnderline(
                          child: DropdownButton2<String>(
                            value: selectedProtocol,
                            isExpanded: false,
                            items: ['http://', 'https://']
                                .map(
                                  (p) => DropdownMenuItem(
                                    value: p,
                                    child: Text(
                                      p,
                                      style: GoogleFonts.manrope(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w500,
                                        color: Colors.black,
                                      ),
                                    ),
                                  ),
                                )
                                .toList(),
                            onChanged: (value) {
                              if (value == null) return;
                              selectedProtocol = value;
                              _loadUrlHistory();
                              _addressEdited();
                              onChanged?.call(controller.text);
                              if (_urlController.text.trim().isNotEmpty) {
                                _fetchDatabaseList();
                              }
                            },
                            buttonStyleData: ButtonStyleData(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                              ),
                              height: 36,
                              width: 95,
                            ),
                            dropdownStyleData: DropdownStyleData(
                              maxHeight: 200,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(8),
                                color: Colors.white,
                              ),
                              offset: const Offset(0, -3),
                            ),
                            iconStyleData: const IconStyleData(
                              icon: Icon(
                                HugeIcons.strokeRoundedArrowDown01,
                                size: 16,
                                color: Colors.black54,
                              ),
                              iconSize: 16,
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        Container(
                          height: 36,
                          width: 1,
                          color: Colors.black.withOpacity(0.2),
                        ),
                      ],
                    ),
                  ),
                ),
                suffixIcon: _isLoading
                    ? Padding(
                        padding: const EdgeInsets.all(12.0),
                        child: SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            valueColor: AlwaysStoppedAnimation<Color>(
                              Colors.black54,
                            ),
                          ),
                        ),
                      )
                    : null,
                filled: true,
                fillColor: Colors.white,
                contentPadding: const EdgeInsets.only(
                  left: 0,
                  right: 20,
                  top: 16,
                  bottom: 16,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
                errorStyle: const TextStyle(color: Colors.white),
              ),
            );
          },
      optionsViewBuilder: (context, onSelected, options) {
        return Align(
          alignment: Alignment.topLeft,
          child: Material(
            elevation: 12.0,
            color: Colors.white,
            borderRadius: BorderRadius.circular(12),
            shadowColor: Colors.black.withOpacity(0.2),
            child: Container(
              margin: const EdgeInsets.only(top: 8),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: Colors.black.withOpacity(0.1),
                  width: 1,
                ),
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 240),
                child: ListView.builder(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  shrinkWrap: true,
                  itemCount: options.length,
                  itemBuilder: (context, index) {
                    final option = options.elementAt(index);
                    return InkWell(
                      onTap: () {
                        onSelected(option);
                      },
                      hoverColor: Colors.black.withOpacity(0.05),
                      borderRadius: BorderRadius.circular(8),
                      child: Container(
                        margin: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 14,
                        ),
                        child: Text(
                          option,
                          style: GoogleFonts.manrope(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            color: Colors.black87,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  /// Dropdown showing list of databases returned by the server.
  Widget _buildDropdown() {
    _databases = _databases.toSet().toList();
    if (!_databases.contains(_selectedDatabase)) {
      _selectedDatabase = null;
    }
    return DropdownButtonHideUnderline(
      child: DropdownButtonFormField2<String>(
        value: _selectedDatabase,
        isExpanded: true,
        decoration: InputDecoration(
          prefixIcon: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12.0),
            child: Icon(
              HugeIcons.strokeRoundedDatabase,
              size: 18,
              color: Colors.black54,
            ),
          ),
          prefixIconConstraints: const BoxConstraints(
            minWidth: 44,
            minHeight: 20,
          ),
          filled: true,
          fillColor: Colors.white,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 14,
          ),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide.none,
          ),
          errorStyle: const TextStyle(color: Colors.white),
        ),
        hint: Text(
          "Select Database",
          style: GoogleFonts.manrope(
            fontSize: 14,
            color: Colors.black.withOpacity(.4),
            fontWeight: FontWeight.w400,
          ),
        ),
        items: _databases
            .toSet()
            .toList()
            .map(
              (db) => DropdownMenuItem<String>(
                value: db,
                child: Text(
                  db,
                  style: GoogleFonts.manrope(
                    color: Colors.black,
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            )
            .toList(),
        onChanged: (value) {
          setState(() {
            _selectedDatabase = value;
            // The message belongs to the database that produced it, so
            // choosing a different one clears it rather than leaving the
            // previous database's complaint over the new selection.
            _errorMessage = null;
            showError = false;
          });
        },
        onMenuStateChange: (isOpen) {},
        validator: (value) {
          if (value == null || value.isEmpty) {
            return 'Please select a database';
          }
          return null;
        },
        dropdownStyleData: DropdownStyleData(
          maxHeight: 200,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            color: Colors.white,
          ),
          offset: const Offset(0, -4),
        ),
        iconStyleData: const IconStyleData(
          icon: Icon(HugeIcons.strokeRoundedArrowDown01, color: Colors.black54),
        ),
      ),
    );
  }
}

/// Fixed-height error slot that keeps the "Next" button from shifting.
class _LoginErrorDisplay extends StatelessWidget {
  final String? error;

  const _LoginErrorDisplay({required this.error});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 40,
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 320),
        switchInCurve: Curves.easeOut,
        switchOutCurve: Curves.easeIn,
        child: error != null
            ? Padding(
                padding: const EdgeInsets.only(bottom: 8.0),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    const Icon(
                      HugeIcons.strokeRoundedAlertCircle,
                      color: Colors.white,
                      size: 18,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        error!,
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
            : const SizedBox.shrink(),
      ),
    );
  }
}
