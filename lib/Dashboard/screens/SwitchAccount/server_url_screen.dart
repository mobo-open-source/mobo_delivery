import 'dart:async';
import 'dart:convert';

import 'package:dropdown_button2/dropdown_button2.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:hugeicons/hugeicons.dart';
import '../../../shared/widgets/loaders/loading_widget.dart';
import '../../../LoginPage/widgets/login_button.dart';
import 'package:odoo_delivery_app/Dashboard/screens/dashboard/pages/dashboard.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/company/session/company_session_manager.dart';
import '../../../core/security/self_signed.dart';
import '../../../LoginPage/models/session_model.dart';
import '../../../LoginPage/services/network_service.dart';
import '../../../LoginPage/services/odoo_database_discovery.dart';
import '../../../LoginPage/services/odoo_server_database.dart';
import 'credentials_screen.dart';

/// Screen used to collect server URL and database details before authentication.
///
/// Features:
/// • Server URL input with protocol selection
/// • URL history suggestions
/// • Automatic database list detection from server
/// • Odoo's own message when the server hides its list and settles on none
/// • Error handling for network and server issues
class ServerUrlScreen extends StatefulWidget {
  final String serverUrl;
  final String database;
  final SessionModel session;

  const ServerUrlScreen({
    super.key,
    required this.serverUrl,
    required this.database,
    required this.session,
  });

  @override
  State<ServerUrlScreen> createState() => _ServerUrlScreenState();
}

/// Handles state management, URL validation, database fetching,
/// and navigation flow for [ServerUrlScreen].
///
/// Responsibilities:
/// • Manage URL history using local storage
/// • Detect working protocol (HTTP/HTTPS)
/// • Fetch database list from server
/// • Handle debounce logic for URL input
/// • Format network and login errors
/// • Control UI loading and error states
class _ServerUrlScreenState extends State<ServerUrlScreen> {
  final TextEditingController _urlController = TextEditingController();
  String _url = '';
  List<String> _urlSuggestions = [];
  Map<String, Map<String, String>> _urlHistory = {};
  List<String> _databases = [];
  String? _selectedDatabase;
  bool _isLoading = false;
  String? _errorMessage;

  /// The server hides its database list (`list_db = False`) but picks its own
  /// database (`db_name` / `dbfilter`): there is nothing to choose, and the
  /// sign-in learns the name.
  bool _serverPicksDatabase = false;

  /// The server hides its database list and the database is settled without
  /// the user: its own ([_serverPicksDatabase], or a detected name) or the one
  /// last signed into on it. The database field stays hidden then.
  bool _databaseSettled = false;
  bool _hideHistorySuggestions = false;
  Timer? _debounce;

  /// Counts the lookups, and the edits that outdate one. The address is looked
  /// up while it is being typed, and the lookup of a half-typed one can fail
  /// long after the full address was found: only the latest may report.
  int _serverCheck = 0;

  /// The database to select once the server lists it: the one the account in
  /// use is signed into, or the one last used at an address from the history.
  String? _databaseToSelect;

  String selectedProtocol = 'https://';
  bool showError = false;
  String? _workingProtocol;

  final NetworkService _networkService = NetworkService();

  /// Initializes listeners and loads saved URL history.
  ///
  /// Called once when the screen is created.
  @override
  void initState() {
    super.initState();
    CompanySessionManager.beginAccountFlow();
    _loadUrlHistory();
    _prefillData();
  }

  /// Cleans up controllers and timers to prevent memory leaks.
  ///
  /// Called when the widget is removed from the widget tree.
  @override
  void dispose() {
    _urlController.dispose();
    _debounce?.cancel();
    CompanySessionManager.endAccountFlow();
    super.dispose();
  }

  /// Initializes form fields with widget-provided server URL and database.
  ///
  /// - Splits protocol from URL and updates text controller
  /// - Fetches available databases from server
  /// - Auto-selects the database if the server lists it. A server that lists
  ///   none and settles on none goes on with it too, without a field: it is
  ///   the database the account this screen was opened from is signed into
  /// - Calls `setState()` to reflect changes
  Future<void> _prefillData() async {
    if (widget.serverUrl.isEmpty) return;

    String url = widget.serverUrl.trim();

    if (url.startsWith('http://')) {
      selectedProtocol = 'http://';
      url = url.replaceFirst('http://', '');
    } else if (url.startsWith('https://')) {
      selectedProtocol = 'https://';
      url = url.replaceFirst('https://', '');
    }

    _url = url;
    _urlController.text = url;
    _databaseToSelect = widget.database;

    final lookup = _fetchDatabaseList(url);
    final check = _serverCheck;
    await lookup;
    // Not once the user has moved on to another address or protocol.
    if (!mounted || check != _serverCheck) return;

    if (widget.database.isNotEmpty &&
        !_databaseSettled &&
        _databases.isEmpty &&
        _workingProtocol != null) {
      // Odoo answered but lists nothing and settles on nothing.
      setState(() {
        _databases = [widget.database];
        _selectedDatabase = widget.database;
        _databaseSettled = true;
        _errorMessage = null;
        showError = false;
      });
    }
  }

  /// Loads stored server URL history from local storage.
  ///
  /// Parses stored JSON entries and prepares:
  /// • URL suggestions list
  /// • URL history mapping for database and username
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

  /// Saves server URL details into local history storage.
  ///
  /// Ensures:
  /// • Protocol is normalized
  /// • Duplicate entries are removed
  /// • Only latest 10 entries are stored
  ///
  /// [protocol] Connection protocol (http or https)
  /// [url] Server host URL
  /// [database] Database name used
  /// [username] Username associated with server
  Future<void> saveUrlHistory({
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
      finalProtocol = 'https';
      finalUrl = finalUrl.replaceFirst('https://', '');
    } else if (finalUrl.startsWith('http://')) {
      finalProtocol = 'http';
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

  /// Handles server URL input changes with debounce logic.
  ///
  /// Triggers database list fetch after delay to reduce
  /// unnecessary network requests. The edit itself takes effect at once: what
  /// was found for the previous address is dropped and a lookup that is still
  /// running is outdated, so Next can't go on with the previous server.
  void _handleUrlChanged(String value) {
    _debounce?.cancel();
    _serverCheck++;
    final url = value.trim();
    setState(() {
      _url = value;
      _databases = [];
      _selectedDatabase = null;
      _databaseToSelect = null;
      _workingProtocol = null;
      _serverPicksDatabase = false;
      _databaseSettled = false;
      _errorMessage = null;
      showError = false;
      _isLoading = url.isNotEmpty;
    });
    if (url.isEmpty) return;
    _debounce = Timer(
      const Duration(milliseconds: 700),
      () => _fetchDatabaseList(url),
    );
  }

  /// Leaves for the dashboard. Nothing may stay underneath: an open account
  /// screen would keep the session checks off for as long as the app runs.
  void _leave() {
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (context) => const Dashboard()),
      (route) => false,
    );
  }

  /// Fetches database list from server using detected or selected protocol.
  ///
  /// Tries multiple protocols if needed and determines working protocol.
  ///
  /// Displays user-friendly error messages on failure.
  /// Resolves the database of a server that will not list its databases.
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

  Future<void> _fetchDatabaseList(String url) async {
    if (!mounted) return;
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
        showError = false;
      });

      String rawUrl = url;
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
          final listing = await _networkService.fetchDatabaseList(
            '$protocol$host',
          );
          if (outdated()) return;

          if (listing.databases.isNotEmpty) {
            setState(() {
              final uniqueDbList = listing.databases.toSet().toList();
              uniqueDbList.sort((a, b) => a.toString().compareTo(b.toString()));
              _databases = uniqueDbList;
              _workingProtocol = protocol;
              _errorMessage = null;
              if (uniqueDbList.length == 1) {
                _selectedDatabase = uniqueDbList.first;
              } else if (uniqueDbList.contains(_databaseToSelect)) {
                _selectedDatabase = _databaseToSelect;
              }
            });
            success = true;
            break;
          }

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

          // Odoo answered and declined to list, and discovery found nothing
          // either: Odoo's own words for that. Every other failure keeps its
          // own message, because nothing has confirmed the address is an Odoo
          // server at all.
          if (listing.listingDisabled) {
            setState(() {
              _workingProtocol = protocol;
              _databases = [];
              _selectedDatabase = null;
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
          _selectedDatabase = null;
          showError = true;
          _errorMessage = _formatLoginError(lastError);
          _workingProtocol = null;
        });
      }
    } catch (e) {
      if (outdated()) return;
      setState(() {
        showError = true;
        _errorMessage = _formatLoginError(e);
        _databases = [];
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

  /// Converts raw network or authentication errors into user-friendly messages.
  ///
  /// Handles cases such as:
  /// • Invalid credentials
  /// • Network failure
  /// • Database not found
  /// • SSL issues
  /// • Server errors
  ///
  /// Returns formatted error message string.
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

  /// Builds the Server URL screen UI.
  ///
  /// Includes:
  /// • Background styling
  /// • Branding header
  /// • Server URL input field
  /// • Database selection
  /// • Error message display
  /// • Continue button with loading state
  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return WillPopScope(
      onWillPop: () async {
        _leave();
        return false;
      },
      child: Scaffold(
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
            Positioned(
              top: 0,
              left: 0,
              child: SafeArea(
                bottom: false,
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    onTap: _leave,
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
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.only(top: 40),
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
            ),
            Padding(
              padding: const EdgeInsets.all(24.0),
              child: SafeArea(
                child: Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(horizontal: 24.0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        const SizedBox(height: 20),
                        const SizedBox(height: 45),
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
                          'Enter your server details to continue',
                          style: GoogleFonts.manrope(
                            color: Colors.white70,
                            fontSize: 14,
                          ),
                        ),
                        const SizedBox(height: 30),
                        _UrlInputField(
                          controller: _urlController,
                          protocol: selectedProtocol,
                          url: _url,
                          isLoading: _isLoading,
                          urlSuggestions: _urlSuggestions,
                          urlHistory: _urlHistory,
                          hideHistorySuggestions: _hideHistorySuggestions,
                          onUrlChanged: _handleUrlChanged,
                          onProtocolChanged: (value) {
                            if (value == null) return;
                            selectedProtocol = value;
                            _handleUrlChanged(_urlController.text);
                          },
                          onDatabaseSelected: (db) => _databaseToSelect = db,
                        ),
                        const SizedBox(height: 16),
                        if (!_databaseSettled && _databases.isNotEmpty)
                          _DatabaseDropdown(
                            databases: _databases,
                            selectedDatabase: _selectedDatabase,
                            onDatabaseChanged: (db) => setState(() {
                              _selectedDatabase = db;
                              // The message belongs to the database that
                              // produced it, so choosing another clears it.
                              _errorMessage = null;
                              showError = false;
                            }),
                          ),
                        if (showError) ...[
                          if (_errorMessage != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 12),
                              child: Text(
                                _errorMessage!,
                                style: GoogleFonts.manrope(color: Colors.white),
                              ),
                            ),
                        ],
                        const SizedBox(height: 30),
                        LoginButton(
                          text: 'Next',
                          isLoading: _isLoading,
                          loadingWidget: const LoadingWidget(
                            color: Colors.white,
                            size: 26,
                            variant: LoadingVariant.staggeredDots,
                          ),
                          onPressed:
                              (!_serverPicksDatabase &&
                                  (_databases.isEmpty ||
                                      _selectedDatabase == null))
                              ? null
                              : () {
                                  setState(() {
                                    showError = true;
                                  });
                                  var url = _url.trim();
                                  url = url.replaceFirst(
                                    RegExp(r'^https?://'),
                                    '',
                                  );
                                  final serverPicksDatabase =
                                      _serverPicksDatabase;
                                  String finalDb = serverPicksDatabase
                                      ? ''
                                      : _selectedDatabase!;
                                  if (finalDb.isEmpty && !serverPicksDatabase) {
                                    setState(
                                      () => _errorMessage =
                                          "Database name is required",
                                    );
                                    return;
                                  }
                                  if (_urlHistory.containsKey(url)) {
                                    final entry = _urlHistory[url]!;

                                    if (_selectedDatabase == null ||
                                        _selectedDatabase!.isEmpty) {
                                      finalDb = entry['db'] ?? "";
                                    }
                                  }

                                  Navigator.push<String>(
                                    context,
                                    MaterialPageRoute(
                                      builder: (_) => SwitchCredentialsScreen(
                                        serverUrl: url,
                                        database: finalDb,
                                        serverPicksDatabase:
                                            serverPicksDatabase,
                                        protocol:
                                            _workingProtocol ??
                                            selectedProtocol,
                                        urlInput: _url,
                                        session: widget.session,
                                      ),
                                    ),
                                  ).then((returnedError) {
                                    if (!mounted ||
                                        returnedError == null ||
                                        returnedError.isEmpty) {
                                      return;
                                    }
                                    setState(() {
                                      _errorMessage = returnedError;
                                      showError = true;
                                    });
                                  });
                                },
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Reusable server URL input field with protocol selector and suggestions.
///
/// Supports:
/// • URL autocomplete suggestions
/// • Protocol selection dropdown
/// • Loading indicator while validating URL
/// • Database auto selection from history
class _UrlInputField extends StatelessWidget {
  final TextEditingController controller;
  final String protocol;
  final String url;
  final bool isLoading;
  final List<String> urlSuggestions;
  final Map<String, Map<String, String>> urlHistory;
  final void Function(String) onUrlChanged;
  final void Function(String?) onProtocolChanged;
  final void Function(String) onDatabaseSelected;
  final bool hideHistorySuggestions;

  const _UrlInputField({
    required this.controller,
    required this.protocol,
    required this.url,
    required this.isLoading,
    required this.urlSuggestions,
    required this.urlHistory,
    required this.onUrlChanged,
    required this.onProtocolChanged,
    required this.onDatabaseSelected,
    required this.hideHistorySuggestions,
  });

  @override
  Widget build(BuildContext context) {
    final validProtocols = ['http://', 'https://'];
    return RawAutocomplete<String>(
      optionsBuilder: (value) {
        if (hideHistorySuggestions) return const Iterable<String>.empty();

        final input = value.text.trim().toLowerCase();
        if (input.isEmpty) return const Iterable<String>.empty();

        return urlSuggestions.where((u) => u.toLowerCase().contains(input));
      },

      onSelected: (selection) {
        String hostOnly = selection;
        final match = RegExp(
          r'^(https?://)',
          caseSensitive: false,
        ).firstMatch(selection);
        if (match != null) {
          final detectedProtocol = match.group(1)!.toLowerCase();
          hostOnly = selection.substring(match.group(0)!.length);
          onProtocolChanged(detectedProtocol);
        }
        controller.text = hostOnly;
        onUrlChanged(hostOnly);
        final entry = urlHistory[selection];
        if (entry != null && entry['db']?.isNotEmpty == true) {
          onDatabaseSelected(entry['db']!);
        }
      },

      fieldViewBuilder: (context, ctrl, focusNode, onSubmitted) {
        return TextFormField(
          controller: controller,
          focusNode: focusNode,
          cursorColor: Colors.black,
          validator: (value) {
            if (value == null || value.isEmpty) {
              return 'Server address is required';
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
              controller.text = hostOnly;
              controller.selection = TextSelection.collapsed(
                offset: hostOnly.length,
              );
              onProtocolChanged(detected);
              onUrlChanged(hostOnly);
              return;
            }
            onUrlChanged(value);
          },
          style: GoogleFonts.manrope(
            color: Colors.black,
            fontSize: 14,
            fontWeight: FontWeight.w500,
          ),
          decoration: InputDecoration(
            hintText: "Enter Server Address",
            hintStyle: GoogleFonts.manrope(
              fontSize: 14,
              fontWeight: FontWeight.w400,
              color: Colors.black.withOpacity(.4),
            ),
            prefixIcon: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(width: 8),
                const Icon(
                  HugeIcons.strokeRoundedServerStack01,
                  size: 20,
                  color: Colors.black54,
                ),
                SizedBox(width: 10),
                DropdownButtonHideUnderline(
                  child: DropdownButton2<String>(
                    value: validProtocols.contains(protocol)
                        ? protocol
                        : 'https://',
                    isExpanded: false,
                    items: validProtocols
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
                    onChanged: onProtocolChanged,
                    buttonStyleData: const ButtonStyleData(
                      padding: EdgeInsets.symmetric(horizontal: 4),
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
                      iconSize: 18,
                      iconEnabledColor: Colors.black54,
                      openMenuIcon: Icon(
                        HugeIcons.strokeRoundedArrowUp01,
                        size: 16,
                        color: Colors.black54,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            suffixIcon: isLoading
                ? Padding(
                    padding: const EdgeInsets.all(12.0),
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: const LoadingWidget(
                        size: 18,
                        color: Colors.black54,
                        variant: LoadingVariant.staggeredDots,
                      ),
                    ),
                  )
                : null,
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
          ),
        );
      },
      optionsViewBuilder: (context, onSelected, options) {
        return Align(
          alignment: Alignment.topLeft,
          child: Material(
            color: Colors.transparent,
            child: Container(
              margin: const EdgeInsets.only(top: 5),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(8),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withOpacity(0.2),
                    blurRadius: 4,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: ListView.builder(
                padding: EdgeInsets.zero,
                shrinkWrap: true,
                itemCount: options.length,
                itemBuilder: (context, index) {
                  final option = options.elementAt(index);
                  return InkWell(
                    onTap: () {
                      onSelected(option);
                    },
                    child: Padding(
                      padding: const EdgeInsets.all(12.0),
                      child: Text(
                        option,
                        style: GoogleFonts.manrope(
                          fontSize: 14,
                          color: Colors.black,
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Dropdown widget for selecting database from fetched database list.
///
/// Displays available databases and allows user selection.
class _DatabaseDropdown extends StatelessWidget {
  final List<String> databases;
  final String? selectedDatabase;
  final void Function(String?) onDatabaseChanged;

  const _DatabaseDropdown({
    required this.databases,
    required this.selectedDatabase,
    required this.onDatabaseChanged,
  });

  @override
  Widget build(BuildContext context) {
    if (databases.isEmpty) return const SizedBox.shrink();

    return DropdownButtonFormField2<String>(
      value: selectedDatabase,
      isExpanded: true,
      hint: Align(
        alignment: Alignment.centerLeft,
        child: Text(
          "Select Database",
          style: GoogleFonts.manrope(
            fontSize: 14,
            fontWeight: FontWeight.w400,
            color: Colors.black.withOpacity(.4),
          ),
        ),
      ),
      items: databases
          .map(
            (db) => DropdownMenuItem(
              value: db,
              child: Text(
                db,
                style: GoogleFonts.manrope(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                  color: Colors.black,
                ),
              ),
            ),
          )
          .toList(),
      onChanged: onDatabaseChanged,
      decoration: InputDecoration(
        prefixIcon: const Padding(
          padding: EdgeInsets.only(left: 8, right: 0),
          child: Icon(
            HugeIcons.strokeRoundedDatabase,
            size: 18,
            color: Colors.black54,
          ),
        ),
        prefixIconConstraints: const BoxConstraints(
          minWidth: 14,
          minHeight: 20,
        ),
        filled: true,
        fillColor: Colors.white,
        contentPadding: const EdgeInsets.symmetric(horizontal: 0, vertical: 14),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
      ),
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
    );
  }
}
