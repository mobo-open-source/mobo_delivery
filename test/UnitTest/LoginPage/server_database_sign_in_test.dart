import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:odoo_delivery_app/Dashboard/screens/SwitchAccount/credentials_screen.dart';
import 'package:odoo_delivery_app/Dashboard/services/storage_service.dart';
import 'package:odoo_delivery_app/LoginPage/models/session_model.dart';
import 'package:odoo_delivery_app/LoginPage/services/odoo_server_database.dart';
import 'package:odoo_delivery_app/LoginPage/views/credential_page.dart';
import 'package:odoo_delivery_app/LoginPage/views/totp_page.dart';
import 'package:odoo_delivery_app/LoginPage/widgets/login_button.dart';
import 'package:odoo_delivery_app/core/company/session/company_session_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A server that hides its database list but picks its own database is
/// signed into once: the login-form session that names the database is the
/// app's session, so Odoo's Devices list shows the phone once.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureStorage = MethodChannel(
    'plugins.it_nomads.com/flutter_secure_storage',
  );
  late _FakeOdooServer server;

  setUpAll(() {
    // The test binding blocks real sockets; the fake server needs loopback.
    HttpOverrides.global = null;
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  setUp(() async {
    server = await _FakeOdooServer.start();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorage, (call) async => null);
    SharedPreferences.setMockInitialValues({});
    await CompanySessionManager.clearSessionCache();
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorage, null);
    await server.close();
  });

  /// Opens the sign-in page for [server] (the add-account one with
  /// [addAccount]), fills it in and taps Sign In, then waits on the real clock
  /// until the page navigates (two seconds at most).
  Future<_RouteLog> signIn(
    WidgetTester tester, {
    String password = 'pw',
    bool addAccount = false,
  }) async {
    final routes = _RouteLog();
    final uri = Uri.parse(server.url);
    await tester.pumpWidget(
      MaterialApp(
        navigatorObservers: [routes],
        home: addAccount
            ? SwitchCredentialsScreen(
                serverUrl: server.url,
                database: '',
                serverPicksDatabase: true,
                protocol: '${uri.scheme}://',
                urlInput: server.url,
                session: SessionModel(sessionId: ''),
              )
            : CredentialsPage(
                protocol: '${uri.scheme}://',
                url: '${uri.host}:${uri.port}',
                database: '',
                serverPicksDatabase: true,
              ),
      ),
    );
    routes.pushed.clear();

    await tester.enterText(
      find.byType(TextFormField).at(0),
      'driver@example.com',
    );
    await tester.enterText(find.byType(TextFormField).at(1), password);
    await tester.ensureVisible(find.byType(LoginButton));
    await tester.tap(find.byType(LoginButton));

    // The page's work is driven without drawing frames, so the page it opens
    // next (the dashboard, the code page) is never built: it would start
    // loading data of its own.
    for (var i = 0; i < 100 && routes.pushed.isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.binding.delayed(Duration.zero);
    }
    // Lets the connection pool's idle timers run out.
    await tester.binding.delayed(const Duration(minutes: 2));
    return routes;
  }

  testWidgets('signs in once and keeps the login-form session', (tester) async {
    final routes = await signIn(tester);

    expect(routes.pushed, hasLength(1), reason: 'went on to the dashboard');
    expect(server.requests.where((r) => r == 'POST /web/login'), hasLength(1));
    expect(server.paths, isNot(contains('/web/session/authenticate')));
    expect(server.paths, isNot(contains('/web/session/destroy')));

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('sessionId'), _FakeOdooServer.formSession);
    expect(prefs.getString('selectedDatabase'), 'picked_db');
    expect(
      await OdooServerDatabase.rememberedDatabase(server.url),
      'picked_db',
    );

    final accounts = await DashboardStorageService().getAccounts();
    expect(accounts, hasLength(1));
    expect(accounts.single['sessionId'], _FakeOdooServer.formSession);
    expect(accounts.single['database'], 'picked_db');
    // Every request after the sign-in went out on the login-form session.
    expect(
      server.cookiesAfterSignIn,
      everyElement(_FakeOdooServer.formSession),
    );
  });

  testWidgets('adding an account signs in once and keeps that session', (
    tester,
  ) async {
    final routes = await signIn(tester, addAccount: true);

    expect(routes.pushed, hasLength(1), reason: 'went on to the dashboard');
    expect(server.requests.where((r) => r == 'POST /web/login'), hasLength(1));
    expect(server.paths, isNot(contains('/web/session/authenticate')));
    expect(server.paths, isNot(contains('/web/session/destroy')));

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('sessionId'), _FakeOdooServer.formSession);
    expect(prefs.getString('selectedDatabase'), 'picked_db');
    expect(
      await OdooServerDatabase.rememberedDatabase(server.url),
      'picked_db',
    );
    final accounts = await DashboardStorageService().getAccounts();
    expect(accounts.single['sessionId'], _FakeOdooServer.formSession);
    expect(accounts.single['database'], 'picked_db');
  });

  testWidgets('shows the reason Odoo gives for refusing the sign-in', (
    tester,
  ) async {
    final routes = await signIn(tester, password: 'wrong');
    await tester.pump();

    expect(routes.pushed, isEmpty);
    expect(
      find.text(
        'Incorrect email or password. Please check your login credentials.',
      ),
      findsOneWidget,
    );
    expect(server.paths, isNot(contains('/web/session/authenticate')));
  });

  testWidgets(
    'an account with two-factor authentication goes to its code page',
    (tester) async {
      server.twoFactor = true;
      final routes = await signIn(tester);

      expect(routes.pushed, hasLength(1));
      final route = routes.pushed.single as MaterialPageRoute<dynamic>;
      final page = route.builder(tester.element(find.byType(CredentialsPage)));
      expect(page, isA<TotpPage>());
      expect(server.paths, isNot(contains('/web/session/authenticate')));
    },
  );
}

class _RouteLog extends NavigatorObserver {
  final pushed = <Route<dynamic>>[];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      pushed.add(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (newRoute != null) pushed.add(newRoute);
  }
}

/// An Odoo server with `list_db = False` that picks the database `picked_db`
/// itself.
class _FakeOdooServer {
  _FakeOdooServer._(this._server);

  static const pageSession = 'page-sid';
  static const formSession = 'form-sid';

  final HttpServer _server;

  /// Whether the account asks for a two-factor code after its password.
  bool twoFactor = false;

  /// Path of every request received, in order.
  final paths = <String>[];

  /// Method and path of every request received, in order.
  final requests = <String>[];

  /// Session cookie of every RPC after the password was accepted.
  final cookiesAfterSignIn = <String?>[];

  bool _signedIn = false;

  String get url => 'http://${_server.address.host}:${_server.port}';

  static Future<_FakeOdooServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = _FakeOdooServer._(server);
    server.listen(fake._handle);
    return fake;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final body = await utf8.decoder.bind(request).join();
    final path = request.uri.path;
    paths.add(path);
    requests.add('${request.method} $path');
    final cookie = RegExp(
      r'session_id=([^;\s]+)',
    ).firstMatch(request.headers.value('cookie') ?? '')?.group(1);
    if (_signedIn &&
        (path.startsWith('/web/session/') ||
            path.startsWith('/web/dataset/'))) {
      cookiesAfterSignIn.add(cookie);
    }

    if (path == '/web/login' && request.method == 'GET') {
      request.response.headers.add(
        'set-cookie',
        'session_id=$pageSession; HttpOnly; Path=/',
      );
      return _html(
        request,
        200,
        '<form action="/web/login"><input type="hidden" name="csrf_token" '
        'value="token"/></form>',
      );
    }
    if (path == '/web/login') {
      final fields = Uri.splitQueryString(body);
      if (fields['password'] != 'pw') {
        return _html(
          request,
          200,
          '<p class="alert alert-danger">Wrong login/password</p>',
        );
      }
      request.response
        ..statusCode = 303
        ..headers.add(
          'location',
          twoFactor ? '/web/login/totp?redirect=' : '/odoo',
        )
        ..headers.add(
          'set-cookie',
          'session_id=$formSession; HttpOnly; Path=/',
        );
      _signedIn = !twoFactor;
      return request.response.close();
    }
    if (path == '/web/session/get_session_info') {
      if (cookie != formSession || !_signedIn) {
        return _json(request, {
          'error': {'code': 100, 'message': 'Odoo Session Expired'},
        });
      }
      return _json(request, {'result': _sessionInfo});
    }
    if (path.startsWith('/web/dataset/call_kw')) {
      final params = (jsonDecode(body) as Map)['params'] as Map;
      return _json(request, {
        'result': _callKw('${params['model']}.${params['method']}', params),
      });
    }
    if (path == '/web/session/destroy' || path == '/web/session/authenticate') {
      return _json(request, {'result': null});
    }
    request.response.statusCode = 404;
    await request.response.close();
  }

  static Object? _callKw(String call, Map params) {
    switch (call) {
      case 'res.users.read':
        return [
          {
            'id': 2,
            'company_id': [1, 'My Company'],
            'company_ids': [1],
            'image_1920': false,
          },
        ];
      case 'res.users.has_group':
        final group = (params['args'] as List).last;
        return group == 'stock.group_stock_user' ||
            group == 'stock.group_stock_manager';
      case 'ir.model.data.check_object_reference':
        return ['ir.ui.menu', 1];
      default:
        return false;
    }
  }

  static const _sessionInfo = {
    'uid': 2,
    'db': 'picked_db',
    'username': 'driver@example.com',
    'name': 'Driver',
    'partner_id': 3,
    'server_version': '18.0',
    'is_system': false,
    'user_context': {'lang': 'en_US', 'tz': 'UTC'},
  };

  static Future<void> _json(HttpRequest request, Object body) {
    request.response
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    return request.response.close();
  }

  static Future<void> _html(HttpRequest request, int status, String body) {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.html
      ..write(body);
    return request.response.close();
  }
}
