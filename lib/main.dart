import 'dart:async';

import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:hive_ce/hive.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:odoo_delivery_app/shared/utils/memory_page_manager.dart';
import 'package:odoo_rpc/odoo_rpc.dart';
import 'package:provider/provider.dart';
import 'package:video_player/video_player.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'Dashboard/services/settings_storage_service.dart';
import 'Dashboard/services/storage_service.dart';
import 'LoginPage/views/login_screen.dart';
import 'LoginPage/views/splash_screen.dart';
import 'NavBars/Pickings/PickingFormPage/models/return_picking.dart';
import 'NavBars/Pickings/PickingListPage/models/picking_model.dart';
import 'core/company/providers/company_provider.dart';
import 'core/company/session/company_session_manager.dart';
import 'core/network/device_user_agent.dart';
import 'core/navigation/global_keys.dart';
import 'core/security/first_launch_guard.dart';
import 'core/providers/theme_provider.dart';
import 'shared/widgets/snackbar.dart';

/// Global Odoo client instance (initialized after login)
OdooClient? client;

/// Base Odoo server URL (set after login)
String url = "";

/// Current authenticated user ID (set after login)
int? userId;

/// Global memory page manager for large binary data buffering
final memoryManager = MemoryPageManager();

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await clearStaleSecureStorageOnFreshInstall();
  GoogleFonts.config.allowRuntimeFetching = false;
  await dotenv.load(fileName: ".env");
  await Hive.initFlutter();
  Hive.registerAdapter(PickingAdapter());
  Hive.registerAdapter(ReturnPickingAdapter());
  await Hive.openBox<Picking>('pickings');
  // Before the first request, so Odoo's Devices list names this phone.
  await DeviceUserAgent.init();
  final settingsStorageService = SettingsStorageService();
  await settingsStorageService.initialize();
  final VideoPlayerController videoController = VideoPlayerController.asset(
    'assets/videos/Delivery.mp4',
  );
  await videoController.initialize();
  videoController.setLooping(false);
  videoController.play();
  runApp(
    MultiProvider(
      providers: [
        Provider<DashboardStorageService>(
          create: (_) => DashboardStorageService(),
        ),
        Provider<SettingsStorageService>.value(value: settingsStorageService),
        ChangeNotifierProvider(create: (_) => ThemeProvider()),
        ChangeNotifierProvider(
          create: (_) {
            final p = CompanyProvider();
            p.initialize();
            return p;
          },
        ),
        ListenableProvider<VideoPlayerController>.value(value: videoController),
        Provider<MemoryPageManager>.value(value: memoryManager),
      ],
      child: LoginApp(),
    ),
  );
}

/// Root widget after providers are set up
///
/// Handles:
/// - Theme switching (light/dark)
/// - Motion reduction (accessibility)
/// - Custom page transitions
/// - Initial route (splash → login)
class LoginApp extends StatefulWidget {
  @override
  _LoginAppState createState() => _LoginAppState();
}

class _LoginAppState extends State<LoginApp> with WidgetsBindingObserver {
  /// Whether the app went to the background since the last session check.
  bool _wasBackgrounded = false;

  @override
  void initState() {
    super.initState();
    CompanySessionManager.onSessionEnded = _onSessionEnded;
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (CompanySessionManager.onSessionEnded == _onSessionEnded) {
      CompanySessionManager.onSessionEnded = null;
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) _wasBackgrounded = true;
    if (state == AppLifecycleState.resumed && _wasBackgrounded) {
      _wasBackgrounded = false;
      // The session may have been ended in Odoo while the app was away
      // (Preferences → Devices → Log out); land on login now rather than at
      // the next refresh.
      unawaited(CompanySessionManager.verifySession());
    }
  }

  /// The server ended the session (Odoo's Preferences → Devices → Log out, a
  /// password change, `db_name` moving to another database): sign out of
  /// that account and open login with the reason.
  ///
  /// The same steps as the Logout button, except the server-side end (the
  /// server already did it) and the other saved accounts, which stay.
  Future<void> _onSessionEnded() async {
    await CompanySessionManager.clearEndedSessionData();
    navigatorKey.currentState?.pushNamedAndRemoveUntil(
      '/login',
      (route) => false,
    );
    final context = navigatorKey.currentContext;
    if (context != null && context.mounted) {
      CustomSnackbar.showError(
        context,
        SessionUnrecoverableException.userMessage,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final themeProvider = Provider.of<ThemeProvider>(context);

    return MaterialApp(
      title: 'Login Page',
      theme: themeProvider.lightTheme,
      darkTheme: themeProvider.darkTheme,
      themeMode: themeProvider.themeMode,
      debugShowCheckedModeBanner: false,

      navigatorKey: navigatorKey,
      scaffoldMessengerKey: scaffoldMessengerKey,

      initialRoute: '/',

      onGenerateRoute: (settings) {
        WidgetBuilder builder;

        switch (settings.name) {
          case '/':
            builder = (context) => SplashScreen();
            break;
          case '/login':
            builder = (context) => LoginScreen();
            break;
          default:
            builder = (context) => SplashScreen();
        }
        return PageRouteBuilder(
          pageBuilder: (context, animation, secondaryAnimation) =>
              builder(context),
          transitionDuration: const Duration(milliseconds: 300),
          reverseTransitionDuration: const Duration(milliseconds: 300),
          transitionsBuilder: (context, animation, secondaryAnimation, child) {
            return FadeTransition(opacity: animation, child: child);
          },
        );
      },
    );
  }
}
