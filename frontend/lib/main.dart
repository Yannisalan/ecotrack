import 'dart:ui' show PlatformDispatcher;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'providers/auth_provider.dart';
import 'providers/settings_provider.dart';
import 'screens/forgot_password_screen.dart';
import 'screens/main_gate.dart';
import 'services/api_service.dart';
import 'services/error_messages.dart';
import 'theme/app_theme.dart';
import 'package:flutter/services.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();

  // Any uncaught framework/async error is logged for developers and never
  // shown to the user — the friendly ErrorWidget below is the only UI.
  FlutterError.onError = (details) {
    logTechnicalError('FlutterError', details.exception, details.stack);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    logTechnicalError('PlatformDispatcher', error, stack);
    return true; // handled
  };
  ErrorWidget.builder = (details) => const _FriendlyErrorScreen();

  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  runApp(const EcoTrackApp());
}

class EcoTrackApp extends StatelessWidget {
  const EcoTrackApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        Provider<ApiService>(create: (_) => ApiService()),
        ChangeNotifierProvider<AuthProvider>(
          create: (ctx) =>
              AuthProvider(ctx.read<ApiService>())..restoreSession(),
        ),
        ChangeNotifierProvider<SettingsProvider>(
          create: (_) => SettingsProvider()..load(),
        ),
      ],
      child: Selector<SettingsProvider, ThemeMode>(
        selector: (_, settings) => settings.themeMode,
        builder: (context, themeMode, _) =>
        MaterialApp(
          title: 'EcoTrack',
          debugShowCheckedModeBanner: false,
          theme: EcoTheme.light(),
          darkTheme: EcoTheme.dark(),
          themeMode: themeMode,
          builder: (context, child) {
            final isDark = Theme.of(context).brightness == Brightness.dark;
            return AnnotatedRegion<SystemUiOverlayStyle>(
              value: SystemUiOverlayStyle(
                statusBarColor: Colors.transparent,
                // Android: icon color
                statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
                // iOS: describes the background, so it's the opposite
                statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
                // Optional: same idea for the Android nav bar
                systemNavigationBarColor: Colors.transparent,
                systemNavigationBarIconBrightness:
                    isDark ? Brightness.light : Brightness.dark,
            ),
            child: child!,
            );
          },
          home: _homeForUri(),
        ),
      ),
    );
  }
}

/// Sends password-reset links to the right screen. The web host rewrites unknown paths
/// to index.html, so the original path and query are still readable here.
Widget _homeForUri() {
  if (kIsWeb) {
    final uri = Uri.base;
    if (uri.path == '/reset-password') {
      return ForgotPasswordScreen(initialToken: uri.queryParameters['token']);
    }
  }
  return const MainGate();
}

/// Shown by [ErrorWidget.builder] when the widget tree throws. Deliberately
/// standalone (no theme extension / provider access) so it can render anywhere.
class _FriendlyErrorScreen extends StatelessWidget {
  const _FriendlyErrorScreen();

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Container(
        color: const Color(0xFF050A0E),
        alignment: Alignment.center,
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.eco_outlined, size: 48, color: Color(0xFF39FF88)),
            const SizedBox(height: 16),
            const Text(
              'Sorry, something went wrong.',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Color(0xFFE8FFF4),
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              'Please try again.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Color(0xFF8FB5A6), fontSize: 14),
            ),
          ],
        ),
      ),
    );
  }
}
