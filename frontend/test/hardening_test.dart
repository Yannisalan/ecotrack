import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';

import 'package:ecotrack_app/providers/auth_provider.dart';
import 'package:ecotrack_app/screens/main_gate.dart';
import 'package:ecotrack_app/services/api_service.dart';
import 'package:ecotrack_app/services/token_store.dart';
import 'package:ecotrack_app/theme/app_theme.dart';

class _Store implements SessionStore {
  String? access;
  String? refresh;

  _Store({this.access, this.refresh});

  @override
  Future<String?> readAccessToken() async => access;

  @override
  Future<String?> readRefreshToken() async => refresh;

  @override
  Future<void> save({
    required String accessToken,
    String? refreshToken,
  }) async {
    access = accessToken;
    if (refreshToken != null) refresh = refreshToken;
  }

  @override
  Future<void> clear() async {
    access = null;
    refresh = null;
  }
}

http.Response _json(Object body, [int status = 200]) => http.Response(
  jsonEncode(body),
  status,
  headers: const {'content-type': 'application/json'},
);

void main() {
  test('login reports that the current policy still needs consent', () async {
    final client = MockClient((req) async {
      expect(req.url.path, '/api/auth/login');
      return _json({
        'access_token': 'a1',
        'refresh_token': 'r1',
        'user': {'name': 'Legacy', 'terms_accepted': false},
        'consent': {'accepted': false, 'policy_version': '2026-10-21'},
      });
    });
    final provider = AuthProvider(
      ApiService(client: client, store: _Store()),
    );

    final error = await provider.login('a@b.com', 'secret123');

    expect(error, isNull);
    expect(provider.consentAccepted, isFalse);
    expect(provider.policyVersion, '2026-10-21');
  });

  test('acceptConsent records the version and unlocks the app', () async {
    final seen = <String, dynamic>{};
    final client = MockClient((req) async {
      if (req.url.path == '/api/auth/login') {
        return _json({
          'access_token': 'a1',
          'refresh_token': 'r1',
          'user': {'name': 'Legacy', 'terms_accepted': false},
          'consent': {'accepted': false, 'policy_version': '2026-10-21'},
        });
      }
      if (req.url.path == '/api/auth/consent') {
        seen.addAll(jsonDecode(req.body) as Map<String, dynamic>);
        return _json({'accepted': true, 'policy_version': '2026-10-21'});
      }
      return _json({'error': 'unexpected'}, 500);
    });
    final provider = AuthProvider(
      ApiService(client: client, store: _Store()),
    );
    await provider.login('a@b.com', 'secret123');

    final error = await provider.acceptConsent();

    expect(error, isNull);
    expect(seen['accepted'], isTrue);
    expect(seen['policy_version'], '2026-10-21');
    expect(provider.consentAccepted, isTrue);
  });

  test('a mid-session consent_required response reopens the gate', () async {
    final client = MockClient((req) async {
      return _json({
        'error': 'Please review and accept the current Terms.',
        'code': 'consent_required',
        'policy_version': '2026-11-01',
      }, 403);
    });
    final provider = AuthProvider(
      ApiService(client: client, store: _Store(access: 'a1')),
    );
    await provider.restoreSession();
    provider.status = AuthStatus.authenticated;
    provider.consentAccepted = true;

    await expectLater(
      provider.api.request('GET', '/api/goals'),
      throwsA(isA<ApiException>()),
    );

    expect(provider.consentAccepted, isFalse);
  });

  test('logout sends the access token so both jtis are revoked', () async {
    String? bearer;
    final client = MockClient((req) async {
      if (req.url.path == '/api/auth/logout') {
        bearer = req.headers['Authorization'];
        expect(jsonDecode(req.body)['refresh_token'], 'r1');
        return _json({'message': 'Logged out'});
      }
      return _json({'error': 'unexpected'}, 500);
    });
    final api = ApiService(client: client, store: _Store(access: 'a1', refresh: 'r1'));
    await api.loadSession();

    await api.logout();

    expect(bearer, 'Bearer a1');
    expect(api.hasSession, isFalse);
  });

  test('deleteAccount sends the current password', () async {
    Map<String, dynamic>? body;
    final client = MockClient((req) async {
      expect(req.method, 'DELETE');
      expect(req.url.path, '/api/auth/account');
      body = jsonDecode(req.body) as Map<String, dynamic>;
      return _json({'message': 'Account deleted'});
    });
    final api = ApiService(client: client, store: _Store(access: 'a1'));
    await api.loadSession();

    await api.deleteAccount('secret123');

    expect(body?['password'], 'secret123');
  });

  test('updateTimezone persists the IANA name', () async {
    Map<String, dynamic>? body;
    final client = MockClient((req) async {
      expect(req.method, 'PATCH');
      expect(req.url.path, '/api/auth/timezone');
      body = jsonDecode(req.body) as Map<String, dynamic>;
      return _json({
        'user': {'name': 'Alex', 'timezone': 'Europe/Paris'},
      });
    });
    final api = ApiService(client: client, store: _Store(access: 'a1'));
    await api.loadSession();

    final user = await api.updateTimezone('Europe/Paris');

    expect(body?['timezone'], 'Europe/Paris');
    expect(user['timezone'], 'Europe/Paris');
  });

  testWidgets('MainGate blocks product screens until consent is accepted', (
    tester,
  ) async {
    final provider = AuthProvider(
      ApiService(
        client: MockClient((req) async => _json({'error': 'unexpected'}, 500)),
        store: _Store(),
      ),
    );
    provider.status = AuthStatus.authenticated;
    provider.consentAccepted = false;
    provider.policyVersion = '2026-10-21';

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AuthProvider>.value(value: provider),
        ],
        child: MaterialApp(theme: EcoTheme.light(), home: const MainGate()),
      ),
    );

    expect(find.text('One quick step before you continue'), findsOneWidget);
    expect(find.text('Accept and continue'), findsOneWidget);
  });
}
