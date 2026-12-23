import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:ecotrack_app/providers/auth_provider.dart';
import 'package:ecotrack_app/providers/calendar_provider.dart';
import 'package:ecotrack_app/providers/dashboard_provider.dart';
import 'package:ecotrack_app/providers/goals_provider.dart';
import 'package:ecotrack_app/providers/history_provider.dart';
import 'package:ecotrack_app/providers/notifications_provider.dart';
import 'package:ecotrack_app/providers/offline_provider.dart';
import 'package:ecotrack_app/providers/settings_provider.dart';
import 'package:ecotrack_app/screens/app_shell.dart';
import 'package:ecotrack_app/services/activity_api.dart';
import 'package:ecotrack_app/services/api_service.dart';
import 'package:ecotrack_app/services/derived_data.dart';
import 'package:ecotrack_app/services/offline.dart';
import 'package:ecotrack_app/theme/app_theme.dart';

http.Response _json(Object body, [int status = 200]) => http.Response(
  jsonEncode(body),
  status,
  headers: const {'content-type': 'application/json'},
);

/// A scripted server. Requests listed in [held] wait until released.
class FakeServer {
  final requests = <String>[];
  final bodies = <String, List<Object?>>{};
  final routes = <String, FutureOr<http.Response> Function(http.Request)>{};
  final held = <String, List<Completer<void>>>{};

  void hold(String route) => held[route] = [];

  Future<void> release(String route, [int index = 0]) async {
    held[route]![index].complete();
    await pumpEventQueue();
  }

  late final api = ApiService(
    client: MockClient((req) async {
      final route = '${req.method} ${req.url.path}';
      requests.add(route);
      if (req.body.isNotEmpty) {
        (bodies[route] ??= []).add(jsonDecode(req.body));
      }
      final waiting = held[route];
      if (waiting != null) {
        final gate = Completer<void>();
        waiting.add(gate);
        await gate.future;
      }
      final handler = routes[route];
      if (handler == null) return _json({'error': 'no route'}, 500);
      return handler(req);
    }),
  );

  int count(String route) => requests.where((r) => r == route).length;
}

Map<String, dynamic> _goal(int id, String title) => {
  'id': id,
  'title': title,
  'metric': 'co2',
  'target_value': 10.0,
  'current_value': 0.0,
  'progress': 0.0,
  'unit': 'kg',
  'status': 'active',
};

Map<String, dynamic> _activity(
  int id, {
  String date = '2026-12-20',
  String category = 'water',
  double quantity = 5,
}) => {
  'id': id,
  'category': category,
  'type': 'tap',
  'quantity': quantity,
  'unit': 'litres',
  'co2_kg': 1.5,
  'date': date,
};

const ActivityDraft _draft = (
  category: 'water',
  type: 'tap',
  quantity: 9,
  unit: 'litres',
  date: '2026-12-21',
);

List<Object?> _ids(List<Map<String, dynamic>> items) =>
    items.map((i) => i['id']).toList();

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('optimistic goals', () {
    late FakeServer server;
    late GoalsProvider goals;

    setUp(() async {
      server = FakeServer();
      server.routes['GET /api/goals'] = (_) => _json([_goal(1, 'a'), _goal(2, 'b'), _goal(3, 'c')]);
      goals = GoalsProvider(server.api);
      await goals.load();
    });

    test('a new goal shows at once and becomes the saved one', () async {
      server.hold('POST /api/goals');
      server.routes['POST /api/goals'] = (_) =>
          _json(_goal(9, 'new'), 201);

      final saving = goals.create(title: 'new', metric: 'co2', targetValue: 10);
      expect(goals.goals.last['title'], 'new');
      expect(goals.goals.last['id'], isNegative);

      await pumpEventQueue();
      await server.release('POST /api/goals');
      expect(await saving, isNull);
      expect(_ids(goals.goals), [1, 2, 3, 9]);
    });

    test('a rejected goal disappears and reports why', () async {
      server.routes['POST /api/goals'] = (_) =>
          _json({'error': 'Please enter a valid target.'}, 400);
      final error = await goals.create(
        title: 'bad',
        metric: 'co2',
        targetValue: 1,
      );
      expect(error, isNotEmpty);
      expect(_ids(goals.goals), [1, 2, 3]);
    });

    test('a failed delete restores only that goal, in its place', () async {
      server.hold('DELETE /api/goals/1');
      server.routes['DELETE /api/goals/1'] = (_) => _json({'error': 'x'}, 500);
      server.routes['DELETE /api/goals/2'] = (_) => _json({});

      final first = goals.remove(1);
      final second = goals.remove(2);
      expect(_ids(goals.goals), [3]);
      expect(await second, isNull);
      // A 500 makes the app ask what the server really has.
      server.routes['GET /api/goals'] = (_) =>
          _json([_goal(1, 'a'), _goal(3, 'c')]);
      await server.release('DELETE /api/goals/1');
      expect(await first, isNotNull);
      expect(_ids(goals.goals), [1, 3]);
    });

    test('deleting a goal that is already gone succeeds', () async {
      server.routes['DELETE /api/goals/1'] = (_) => _json({'error': 'x'}, 404);
      expect(await goals.remove(1), isNull);
      expect(_ids(goals.goals), [2, 3]);
    });

    test('a failed edit restores the previous values', () async {
      server.routes['PATCH /api/goals/1'] = (_) => _json({'error': 'x'}, 500);
      server.routes['PUT /api/goals/1'] = (_) => _json({'error': 'x'}, 500);
      final saving = goals.update(1, {'title': 'edited'});
      expect(goals.goals.first['title'], 'edited');
      expect(await saving, isNotNull);
      expect(goals.goals.first['title'], 'a');
    });

    test('a load that began before a delete cannot bring it back', () async {
      server.hold('GET /api/goals');
      server.routes['DELETE /api/goals/1'] = (_) => _json({});
      final loading = goals.load();
      await pumpEventQueue();
      await goals.remove(1);

      // The stale response still contains goal 1, so it is asked for again.
      await server.release('GET /api/goals');
      expect(_ids(goals.goals), [2, 3]);
      server.routes['GET /api/goals'] = (_) => _json([_goal(2, 'b'), _goal(3, 'c')]);
      await server.release('GET /api/goals', 1);
      await loading;
      expect(_ids(goals.goals), [2, 3]);
      expect(goals.loading, isFalse);
    });

    test('responses after dispose are ignored', () async {
      server.hold('GET /api/goals');
      final loading = goals.load();
      await pumpEventQueue();
      goals.dispose();
      await server.release('GET /api/goals');
      await loading; // would throw if it notified
    });
  });

  group('optimistic history', () {
    late FakeServer server;
    late HistoryProvider history;

    setUp(() async {
      server = FakeServer();
      server.routes['GET /api/activities'] = (_) => _json({
        'activities': [_activity(2), _activity(1, date: '2026-12-10')],
        'total': 2,
      });
      history = HistoryProvider(server.api);
      await history.load();
    });

    test('create shows a pending row, then the saved one', () async {
      server.hold('POST /api/activities');
      server.routes['POST /api/activities'] = (_) =>
          _json({'activity': _activity(3, date: '2026-12-21')}, 201);
      final saving = history.create(_draft);
      expect(history.items.first['pending'], isTrue);
      await pumpEventQueue();
      await server.release('POST /api/activities');
      final result = await saving;
      expect((result.queued, result.error), (false, null));
      expect(_ids(history.items), [3, 2, 1]);
      expect(history.items.first.containsKey('pending'), isFalse);
      expect(history.total, 3);
    });

    test('create is rolled back when the server refuses it', () async {
      server.routes['POST /api/activities'] = (_) => _json({'error': 'x'}, 500);
      final result = await history.create(_draft);
      expect(result.error, isNotNull);
      expect(_ids(history.items), [2, 1]);
      expect(history.total, 2);
      expect(await OfflineQueue.load(), isEmpty);
    });

    test('create is queued when offline', () async {
      server.routes['POST /api/activities'] = (_) =>
          throw http.ClientException('offline');
      final result = await history.create(_draft);
      expect((result.queued, result.error), (true, null));
      expect(_ids(history.items), [2, 1]);
      expect((await OfflineQueue.load()).single['quantity'], 9);
    });

    test('an entry outside the current filter is not shown', () async {
      server.routes['POST /api/activities'] = (_) =>
          _json({'activity': _activity(3)}, 201);
      await history.setCategory('waste');
      final before = _ids(history.items);
      await history.create(_draft);
      expect(_ids(history.items), before);
    });

    test('delete is immediate and undone on failure', () async {
      server.routes['DELETE /api/activities/2'] = (_) =>
          _json({'error': 'x'}, 500);
      final deleting = history.delete(2);
      expect(_ids(history.items), [1]);
      expect(await deleting, isNotNull);
      expect(_ids(history.items), [2, 1]);
      expect(history.total, 2);
    });

    test('two edits of one entry reach the server in order', () async {
      http.Response echo(http.Request req) {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        return _json({'activity': {..._activity(2), ...body}});
      }

      for (final method in ['PUT', 'PATCH']) {
        server.routes['$method /api/activities/2'] = echo;
      }
      ActivityDraft quantity(double q) => (
        category: 'water',
        type: 'tap',
        quantity: q,
        unit: 'litres',
        date: '2026-12-20',
      );
      final first = history.edit(2, quantity(7));
      final second = history.edit(2, quantity(8));
      expect(history.items.first['quantity'], 8);
      await pumpEventQueue(times: 1);
      await Future.wait([first, second]);
      final sent = server.bodies.entries
          .firstWhere((e) => e.key.endsWith('/api/activities/2'))
          .value;
      expect([for (final b in sent) (b as Map)['quantity']], [7, 8]);
      expect(history.items.first['quantity'], 8);
    });
  });

  group('optimistic notifications', () {
    late FakeServer server;
    late NotificationsProvider provider;

    setUp(() async {
      server = FakeServer();
      server.routes['GET /api/notifications'] = (_) => _json({
        'notifications': [
          {'id': 1, 'read': false},
          {'id': 2, 'read': false},
        ],
      });
      server.routes['GET /api/notifications/preferences'] = (_) => _json({
        'preferences': {'daily_reminder': true, 'trend_alerts': true},
      });
      provider = NotificationsProvider(server.api);
      await provider.load();
      await provider.loadPreferences();
    });

    test('failures are undone and reported', () async {
      expect(provider.unread, 2);
      final read = provider.markRead(1);
      expect(provider.unread, 1);
      expect(await read, isNotNull);
      expect(provider.unread, 2);

      final dismissed = provider.dismiss(2);
      expect(_ids(provider.items), [1]);
      expect(await dismissed, isNotNull);
      expect(_ids(provider.items), [1, 2]);

      final all = provider.markAllRead();
      expect(provider.unread, 0);
      expect(await all, isNotNull);
      expect(provider.unread, 2);
    });

    test('one failing switch does not revert another', () async {
      server.routes['PUT /api/notifications/preferences'] = (req) {
        final change = jsonDecode(req.body) as Map<String, dynamic>;
        if (change.containsKey('trend_alerts')) {
          return _json({'error': 'x'}, 500);
        }
        return _json({
          'preferences': {
            'daily_reminder': true,
            'trend_alerts': true,
            ...change,
          },
        });
      };
      final a = provider.updatePreference('daily_reminder', false);
      final b = provider.updatePreference('trend_alerts', false);
      expect(provider.preferences!['daily_reminder'], isFalse);
      expect(provider.preferences!['trend_alerts'], isFalse);
      expect(await Future.wait([a, b]), [true, false]);
      expect(provider.preferences!['daily_reminder'], isFalse);
      expect(provider.preferences!['trend_alerts'], isTrue);
    });
  });

  test('a failed timezone change is undone', () async {
    final server = FakeServer();
    final auth = AuthProvider(server.api)
      ..user = {'id': 1, 'name': 'A', 'timezone': 'Europe/Paris'};
    final saving = auth.updateTimezone('Asia/Tokyo');
    expect(auth.timezoneName, 'Asia/Tokyo');
    expect(await saving, isNotNull);
    expect(auth.timezoneName, 'Europe/Paris');
  });

  group('dashboard', () {
    http.Response bundle(http.Request req) => _json({
      'summary': {'period': req.url.queryParameters['period']},
      'score': {
        'eco_score': {'grade': 'A'},
        'explanation': {'x': 1},
      },
      'recommendations': {
        'recommendations': [
          {'category': 'water'},
        ],
      },
      'compare': {'change': 1},
    });

    test('needs one request and remembers the other period', () async {
      final server = FakeServer();
      server.routes['GET /api/stats/dashboard'] = bundle;
      final provider = DashboardProvider(server.api);
      await provider.load();
      expect(server.requests, ['GET /api/stats/dashboard']);
      expect(provider.score!['grade'], 'A');
      expect(provider.recommendations, hasLength(1));

      await provider.setPeriod('month');
      final back = provider.setPeriod('week');
      expect(provider.summary!['period'], 'week'); // before the response
      await back;

      // After a data change, the month held in memory is out of date.
      await provider.load();
      final month = provider.setPeriod('month');
      expect(provider.summary!['period'], 'week');
      await month;
      expect(provider.summary!['period'], 'month');
    });

    test('falls back to the older endpoints', () async {
      final server = FakeServer();
      server.routes['GET /api/stats/dashboard'] = (_) =>
          _json({'error': 'x'}, 404);
      server.routes['GET /api/stats/summary'] = (_) => _json({'period': 'week'});
      server.routes['GET /api/stats/score'] = (_) => _json({
        'eco_score': {'grade': 'B'},
      });
      server.routes['GET /api/stats/recommendations'] = (_) =>
          _json({'recommendations': []});
      server.routes['GET /api/stats/compare'] = (_) => _json({'change': 2});
      final provider = DashboardProvider(server.api);
      await provider.load();
      await provider.load();
      expect(provider.error, isNull);
      expect(provider.score!['grade'], 'B');
      expect(provider.comparison!['change'], 2);
      expect(server.count('GET /api/stats/dashboard'), 1);
    });
  });

  test('the calendar ignores a response for a month that was left', () async {
    final server = FakeServer()..hold('GET /api/stats/calendar');
    server.routes['GET /api/stats/calendar'] = (req) => _json({
      'days': [
        {'month': req.url.queryParameters['month']},
      ],
    });
    final calendar = CalendarProvider(server.api);
    final first = calendar.load();
    final second = calendar.previousMonth();
    await pumpEventQueue();
    await server.release('GET /api/stats/calendar', 1);
    await server.release('GET /api/stats/calendar', 0);
    await Future.wait([first, second]);
    expect(calendar.days.single['month'], calendar.monthKeyValue);
  });

  test('derived refreshes are combined and never miss a change', () async {
    var runs = 0;
    var gate = Completer<void>();
    final refresher = DerivedDataRefresher([
      RefreshSource(() {
        runs++;
        return gate.future;
      }, failed: () => false),
    ]);
    final all = [for (var i = 0; i < 5; i++) refresher.refresh()];
    expect(runs, 1);
    final first = gate;
    gate = Completer<void>()..complete();
    first.complete();
    await Future.wait(all);
    expect(runs, 2);
  });

  test('activity options are requested once per client', () async {
    final server = FakeServer();
    server.routes['GET /api/activities/options'] = (_) => _json({
      'categories': {
        'water': {
          'unit': 'litres',
          'types': ['tap'],
        },
      },
    });
    await server.api.getActivityOptions();
    await server.api.getActivityOptions();
    expect(server.count('GET /api/activities/options'), 1);
  });

  test('export reads every page', () async {
    final server = FakeServer();
    server.routes['GET /api/activities'] = (req) {
      final offset = int.parse(req.url.queryParameters['offset']!);
      final limit = int.parse(req.url.queryParameters['limit']!);
      return _json({
        'activities': [
          for (var i = offset; i < offset + limit && i < 450; i++) _activity(i),
        ],
        'total': 450,
      });
    };
    expect(await server.api.listAllActivities(), hasLength(450));
    expect(server.requests, hasLength(3));
  });

  group('offline queue', () {
    Map<String, dynamic> item(int n) => {
      'category': 'water',
      'type': 'tap',
      'quantity': n,
      'date': '2026-12-20',
    };

    http.Response accept(http.Request req) {
      final sent = (jsonDecode(req.body) as Map)['activities'] as List;
      return _json({
        'results': [
          for (final _ in sent) {'ok': true},
        ],
      });
    }

    test('only sends entries that belong to the signed-in user', () async {
      final server = FakeServer()..api.userId = 1;
      server.routes['POST /api/activities/batch'] = accept;
      await OfflineQueue.add(item(1), owner: 1);
      await OfflineQueue.add(item(2), owner: 2);
      final provider = OfflineProvider(server.api);
      await provider.refreshCount();
      expect(provider.pending, 1);

      expect(await provider.sync(), 1);
      final body = server.bodies['POST /api/activities/batch']!.single as Map;
      expect(body['activities'], [item(1)]); // and no owner field
      expect((await OfflineQueue.load()).single['owner'], 2);
    });

    test('uses one request for many entries', () async {
      final server = FakeServer()..api.userId = 1;
      server.routes['POST /api/activities/batch'] = accept;
      for (var i = 0; i < 20; i++) {
        await OfflineQueue.add(item(i), owner: 1);
      }
      expect(await OfflineQueue.flush(server.api), 20);
      expect(server.requests, hasLength(1));
      expect(await OfflineQueue.load(), isEmpty);
    });

    test('keeps everything when the request fails', () async {
      for (final status in [401, 429, 500, 503]) {
        SharedPreferences.setMockInitialValues({});
        final server = FakeServer()..api.userId = 1;
        server.routes['POST /api/activities/batch'] = (_) =>
            _json({'error': 'x'}, status);
        await OfflineQueue.add(item(1), owner: 1);
        expect(await OfflineQueue.flush(server.api), 0);
        expect(await OfflineQueue.load(), hasLength(1), reason: '$status');
      }
    });

    test('keeps an entry added while a sync is running', () async {
      final server = FakeServer()..api.userId = 1;
      server.hold('POST /api/activities/batch');
      server.routes['POST /api/activities/batch'] = accept;
      await OfflineQueue.add(item(1), owner: 1);
      final flushing = OfflineQueue.flush(server.api);
      await pumpEventQueue();
      await OfflineQueue.add(item(2), owner: 1);
      server.held.remove('POST /api/activities/batch')![0].complete();
      expect(await flushing, 2);
      expect(server.bodies['POST /api/activities/batch'], hasLength(2));
      expect(await OfflineQueue.load(), isEmpty);
    });
  });

  test('themes are built once', () {
    expect(identical(AppTheme.light(), AppTheme.light()), isTrue);
    expect(identical(AppTheme.dark(), AppTheme.dark()), isTrue);
  });

  group('app shell', () {
    late FakeServer server;

    setUp(() {
      server = FakeServer();
      server.routes.addAll({
        'GET /api/stats/dashboard': (_) => _json({
          'summary': {
            'total_co2_kg': 0,
            'by_category': <String, dynamic>{},
            'daily': <Object>[],
          },
          'score': {'eco_score': null, 'explanation': null},
          'recommendations': {'recommendations': <Object>[]},
          'compare': null,
        }),
        'GET /api/goals': (_) => _json([_goal(1, 'Bike more')]),
        'GET /api/achievements': (_) => _json({
          'achievements': <Object>[],
          'streak': {'current': 4, 'longest': 6},
          'metrics': {'activities': 12},
        }),
        'GET /api/challenges': (_) => _json({'challenges': <Object>[]}),
        'GET /api/insights': (_) => _json({'has_data': false}),
        'GET /api/notifications': (_) => _json({'notifications': <Object>[]}),
        'GET /api/activities': (_) => _json({
          'activities': [_activity(1)],
          'total': 1,
        }),
        'GET /api/activities/options': (_) => _json({
          'categories': {
            'water': {
              'unit': 'litres',
              'types': ['tap'],
            },
          },
        }),
      });
    });

    Future<void> open(WidgetTester tester) async {
      tester.view.physicalSize = const Size(900, 3600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider<ApiService>.value(value: server.api),
            ChangeNotifierProvider(
              create: (_) => AuthProvider(server.api)
                ..user = {'id': 1, 'name': 'Sam', 'email': 's@example.com'},
            ),
            ChangeNotifierProvider(create: (_) => SettingsProvider()),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const AppShellProviders(),
          ),
        ),
      );
      await settle(tester);
    }

    testWidgets('starts with seven requests, visible data first', (
      tester,
    ) async {
      await open(tester);
      expect(server.requests, hasLength(7));
      expect(server.requests.toSet(), hasLength(7));
      expect(server.requests.sublist(5).toSet(), {
        'GET /api/goals',
        'GET /api/insights',
      });
      // Tabs are built when first opened.
      expect(find.text('Bike more', skipOffstage: false), findsNothing);
      await tester.tap(find.text('Goals'));
      await settle(tester);
      expect(find.text('Bike more'), findsOneWidget);
      expect(server.requests, hasLength(7));
    });

    testWidgets('logging closes at once and offers a retry on failure', (
      tester,
    ) async {
      await open(tester);
      server.routes['POST /api/activities'] = (_) => _json({'error': 'x'}, 500);
      server.hold('POST /api/activities');
      await tester.tap(find.text('Log Action'));
      await settle(tester);
      await tester.tap(find.text('Save Activity'));
      await tester.tap(find.text('Save Activity'), warnIfMissed: false);
      await settle(tester);
      expect(find.text('Save Activity'), findsNothing);
      expect(find.text('Saving…'), findsOneWidget);
      expect(server.count('POST /api/activities'), 1);

      server.held.remove('POST /api/activities')![0].complete();
      await settle(tester);
      expect(find.text('Saving…'), findsNothing);
      expect(find.textContaining('could not confirm'), findsOneWidget);

      server.routes['POST /api/activities'] = (_) =>
          _json({'activity': _activity(2)}, 201);
      final goalLoads = server.count('GET /api/goals');
      await tester.tap(find.text('Retry'));
      await settle(tester);
      expect(server.count('POST /api/activities'), 2);
      // The first attempt may have been saved: the server must not count twice.
      final sent = server.bodies['POST /api/activities']!.cast<Map>();
      expect([for (final body in sent) body['resend']], [null, true]);
      expect(server.count('GET /api/goals'), goalLoads + 1);
    });

    testWidgets('a failed goal delete brings the card back with a message', (
      tester,
    ) async {
      await open(tester);
      server.routes['DELETE /api/goals/1'] = (_) => _json({'error': 'x'}, 500);
      server.hold('DELETE /api/goals/1');
      await tester.tap(find.text('Goals'));
      await settle(tester);
      await tester.tap(find.byTooltip('Delete goal'));
      await tester.pump();
      expect(find.text('Bike more'), findsNothing);
      await settle(tester);
      server.held.remove('DELETE /api/goals/1')![0].complete();
      await settle(tester);
      expect(find.text('Bike more'), findsOneWidget);
      expect(find.byType(SnackBar), findsOneWidget);
    });
  });
}

/// The home screen animates forever, so `pumpAndSettle` would never return.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}
