import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:odoo_delivery_app/core/company/services/connectivity_service.dart';
import 'package:odoo_delivery_app/core/company/session/company_session_manager.dart';
import 'package:odoo_rpc/odoo_rpc.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A session Odoo has ended must stay ended in the app.
///
/// Odoo's Preferences → Devices → Log out deletes the device's session, and a
/// new `db_name` makes the server drop sessions of the old database. The app
/// used to answer the resulting failure by signing in again with the saved
/// password, so the browser was logged out and the app carried on.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  late _FakeOdooServer server;
  late int endedCalls;

  setUpAll(() {
    // The test binding blocks real sockets; the fake server needs loopback.
    HttpOverrides.global = null;
  });

  setUp(() async {
    server = await _FakeOdooServer.start();
    // A password is saved, so a quiet re-login would be possible. It must not
    // happen.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async => call.method == 'read' ? 'secret' : null,
        );
    SharedPreferences.setMockInitialValues({
      'loggedInAccounts': jsonEncode([
        {
          'url': server.url,
          'database': 'demo',
          'userLogin': 'driver@example.com',
          'userName': 'Driver',
          'userId': 2,
          'sessionId': 'old-sid',
        },
        {
          'url': server.url,
          'database': 'other',
          'userLogin': 'driver@example.com',
          'userName': 'Driver',
          'userId': 2,
          'sessionId': 'other-sid',
        },
      ]),
    });
    await CompanySessionManager.clearSessionCache();
    endedCalls = 0;
    CompanySessionManager.onSessionEnded = () async => endedCalls++;
  });

  tearDown(() async {
    CompanySessionManager.onSessionEnded = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await server.close();
  });

  Future<void> login() => CompanySessionManager.loginFromBrowserSession(
    sessionId: 'old-sid',
    url: server.url,
    database: 'demo',
    sessionInfo: _sessionInfo,
  );

  Future<dynamic> readUser() => CompanySessionManager.safeCallKwWithoutCompany({
    'model': 'res.users',
    'method': 'read',
    'args': [
      [2],
      ['id'],
    ],
    'kwargs': {},
  });

  /// Waits for the fire-and-forget `/web/session/destroy` requests.
  Future<void> destroyRequests(int count) async {
    for (var i = 0; i < 100 && server.destroyed.length < count; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  group('a call on a session the server ended', () {
    test('signs out, and never signs in again by password', () async {
      await login();
      server.callKw = _Answer.sessionExpired;
      server.sessionInfo = _Answer.sessionExpired;

      await expectLater(
        readUser(),
        throwsA(isA<SessionUnrecoverableException>()),
      );

      expect(endedCalls, 1);
      expect(server.paths, contains('/web/session/get_session_info'));
      expect(server.paths, isNot(contains('/web/session/authenticate')));
      // The dead session's anonymous cookie is not kept as the session id.
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('sessionId'), 'old-sid');
    });

    test(
      'a 404 page once db_name moved the server is an ended session',
      () async {
        await login();
        server.callKw = _Answer.notFoundPage;
        server.sessionInfo = _Answer.notFoundPage;

        await expectLater(
          readUser(),
          throwsA(isA<SessionUnrecoverableException>()),
        );
        expect(endedCalls, 1);
        expect(server.paths, isNot(contains('/web/session/authenticate')));
      },
    );

    test('a 404 page while the database server is down keeps the user in',
        () async {
      await login();
      server.callKw = _Answer.notFoundPage;
      server.sessionInfo = _Answer.notFoundPage;
      server.healthy = false;

      await expectLater(
        readUser(),
        throwsA(isA<ServerUnreachableException>()),
      );
      expect(endedCalls, 0);
    });

    test('concurrent failures ask the server once and sign out once', () async {
      await login();
      server.callKw = _Answer.sessionExpired;
      server.sessionInfo = _Answer.sessionExpired;
      server.sessionInfoDelay = const Duration(milliseconds: 300);

      final calls = [readUser(), readUser(), readUser()];
      for (final call in calls) {
        await expectLater(call, throwsA(isA<SessionUnrecoverableException>()));
      }
      expect(endedCalls, 1);
      expect(
        server.paths.where((p) => p == '/web/session/get_session_info'),
        hasLength(1),
      );
    });

    test('not while an account flow replaces the session', () async {
      await login();
      server.callKw = _Answer.sessionExpired;
      server.sessionInfo = _Answer.sessionExpired;
      CompanySessionManager.beginAccountFlow();
      addTearDown(CompanySessionManager.endAccountFlow);

      await expectLater(
        readUser(),
        throwsA(isA<SessionUnrecoverableException>()),
      );
      expect(endedCalls, 0);
    });
  });

  group('a call that only looked like an ended session', () {
    test('retries once when the session still holds', () async {
      await login();
      server.callKw = _Answer.htmlOnce;

      expect(await readUser(), [
        {'id': 2},
      ]);
      expect(endedCalls, 0);
      expect(server.paths, isNot(contains('/web/session/authenticate')));
    });

    test('an unreachable server keeps the session', () async {
      await login();
      server.callKw = _Answer.sessionExpired;
      server.sessionInfo = _Answer.unreachable;

      await expectLater(readUser(), throwsA(isA<http.ClientException>()));
      expect(endedCalls, 0);
    });

    test('an ordinary server error is not a session problem', () async {
      await login();
      server.callKw = _Answer.serverError;

      await expectLater(readUser(), throwsA(isA<OdooException>()));
      expect(server.paths, isNot(contains('/web/session/get_session_info')));
      expect(endedCalls, 0);
    });
  });

  group('verifySession, for the app coming back to the foreground', () {
    test('signs out when the session was ended', () async {
      await login();
      server.sessionInfo = _Answer.sessionExpired;

      await CompanySessionManager.verifySession();
      expect(endedCalls, 1);
    });

    test('does nothing while the session holds', () async {
      await login();

      await CompanySessionManager.verifySession();
      expect(endedCalls, 0);
    });

    test('does nothing when no one is signed in', () async {
      await CompanySessionManager.verifySession();
      expect(server.paths, isEmpty);
      expect(endedCalls, 0);
    });
  });

  group('the sign-out after the server ended the session', () {
    test('forgets only that account and ends nothing on the server', () async {
      await login();

      await CompanySessionManager.clearEndedSessionData();
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(server.destroyed, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      final kept = jsonDecode(prefs.getString('loggedInAccounts')!) as List;
      expect(kept.map((a) => a['database']), ['other']);
      expect(prefs.getBool('isLoggedIn'), isFalse);
    });
  });

  group('logout ends the sessions in Odoo', () {
    Future<BuildContext> pumpHost(WidgetTester tester) async {
      late BuildContext captured;
      await tester.pumpWidget(
        MaterialApp(
          routes: {'/login': (_) => const Text('login screen')},
          home: Builder(
            builder: (context) {
              captured = context;
              return const Text('signed in');
            },
          ),
        ),
      );
      return captured;
    }

    testWidgets('the active one under the id Odoo rotated it to, and the '
        'saved accounts it forgets', (tester) async {
      final context = await pumpHost(tester);
      await tester.runAsync(() async {
        await login();
        server.setCookie = 'session_id=new-sid; HttpOnly; Path=/';
        await readUser();
        server.setCookie = null;

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('sessionId'), 'new-sid');

        await CompanySessionManager.logout(context);
        await destroyRequests(2);
      });
      await tester.pumpAndSettle();

      expect(
        server.destroyed,
        unorderedEquals(['session_id=new-sid', 'session_id=other-sid']),
      );
      expect(find.text('login screen'), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('loggedInAccounts'), isNull);
    });
  });
}

enum _Answer {
  ok,
  sessionExpired,
  notFoundPage,
  htmlOnce,
  serverError,
  unreachable,
}

/// A loopback stand-in for the Odoo server: the app's clients all share the
/// real `ioClient`, so the calls are answered at the socket level.
class _FakeOdooServer {
  _FakeOdooServer._(this._server);

  final HttpServer _server;

  _Answer callKw = _Answer.ok;
  _Answer sessionInfo = _Answer.ok;

  /// How long `/web/session/get_session_info` takes to answer.
  Duration sessionInfoDelay = Duration.zero;

  /// Whether `/web/health` says the server and its database are up.
  bool healthy = true;

  /// `Set-Cookie` header to attach to `call_kw` answers.
  String? setCookie;

  /// Path of every request received, in order.
  final paths = <String>[];

  /// `Cookie` header of every `/web/session/destroy` request.
  final destroyed = <String?>[];

  String get url => 'http://${_server.address.host}:${_server.port}';

  static Future<_FakeOdooServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = _FakeOdooServer._(server);
    server.listen(fake._handle);
    return fake;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    await utf8.decoder.bind(request).join();
    final path = request.uri.path;
    paths.add(path);
    if (path == '/web/session/destroy') {
      destroyed.add(request.headers.value('cookie'));
      return _json(request, {'result': null});
    }
    if (path == '/web/session/get_session_info') {
      await Future<void>.delayed(sessionInfoDelay);
      return _answer(request, sessionInfo, {'uid': 2, 'db': 'demo'});
    }
    if (path == '/web/health') {
      return healthy
          ? _json(request, {'status': 'pass'})
          : _html(request, 500, '<html><body>Database down</body></html>');
    }
    if (path.startsWith('/web/dataset/call_kw')) {
      final answer = callKw;
      if (answer == _Answer.htmlOnce) callKw = _Answer.ok;
      return _answer(request, answer, [
        {'id': 2},
      ], setCookie: setCookie);
    }
    request.response.statusCode = 404;
    await request.response.close();
  }

  Future<void> _answer(
    HttpRequest request,
    _Answer answer,
    Object result, {
    String? setCookie,
  }) async {
    switch (answer) {
      case _Answer.ok:
        return _json(request, {'result': result}, setCookie: setCookie);
      case _Answer.sessionExpired:
        return _json(request, {
          'error': {'code': 100, 'message': 'Odoo Session Expired'},
        }, setCookie: 'session_id=anonymous-sid; HttpOnly; Path=/');
      case _Answer.notFoundPage:
        return _html(request, 404, '<html><body>404 Not Found</body></html>');
      case _Answer.htmlOnce:
        return _html(request, 200, '<html><body>Login</body></html>');
      case _Answer.serverError:
        return _json(request, {
          'error': {
            'code': 200,
            'message': 'Odoo Server Error',
            'data': {'message': 'You can only enter positive quantities.'},
          },
        });
      case _Answer.unreachable:
        // The connection drops before any answer, as when the server goes
        // away mid-request.
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.destroy();
        return;
    }
  }

  Future<void> _json(
    HttpRequest request,
    Map<String, dynamic> body, {
    String? setCookie,
  }) async {
    request.response.headers.contentType = ContentType.json;
    if (setCookie != null) {
      request.response.headers.set('set-cookie', setCookie);
    }
    request.response.write(jsonEncode({'jsonrpc': '2.0', 'id': 1, ...body}));
    await request.response.close();
  }

  Future<void> _html(HttpRequest request, int status, String body) async {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.html
      ..write(body);
    await request.response.close();
  }
}

/// `session_info` as Odoo's web client hands it to a browser session.
const Map<String, dynamic> _sessionInfo = {
  'uid': 2,
  'is_system': false,
  'name': 'Driver',
  'login': 'driver@example.com',
  'partner_id': 3,
  'company_id': 1,
  'company_name': 'Main',
  'server_version': '19.0',
  'user_context': {'lang': 'en_US', 'tz': 'Europe/Brussels'},
};
