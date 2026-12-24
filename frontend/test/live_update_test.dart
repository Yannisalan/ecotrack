import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:ecotrack_app/providers/achievements_provider.dart';
import 'package:ecotrack_app/providers/auth_provider.dart';
import 'package:ecotrack_app/providers/dashboard_provider.dart';
import 'package:ecotrack_app/providers/goals_provider.dart';
import 'package:ecotrack_app/providers/history_provider.dart';
import 'package:ecotrack_app/providers/insights_provider.dart';
import 'package:ecotrack_app/providers/settings_provider.dart';
import 'package:ecotrack_app/screens/app_shell.dart';
import 'package:ecotrack_app/services/api_service.dart';
import 'package:ecotrack_app/services/derived_data.dart';
import 'package:ecotrack_app/services/offline.dart';
import 'package:ecotrack_app/theme/app_theme.dart';

const _day = '2026-12-20';

/// A small working backend: totals are always computed from [activities], so a
/// screen that disagrees with it is showing stale data.
class Backend {
  final activities = <Map<String, dynamic>>[];
  final goals = <Map<String, dynamic>>[];
  final requests = <String>[];
  var _nextId = 1;

  /// Route -> how many of the next calls fail, after doing their work.
  final failures = <String, int>{};

  /// Routes whose next call is carried out but whose connection then drops.
  final dropped = <String>{};

  /// Routes the server rejects as invalid, without doing anything.
  final refused = <String>{};

  /// Routes that wait, after computing their answer, until released.
  final gates = <String, Completer<void>>{};

  /// Extra waiting time for each request, before it is carried out.
  Future<void> Function()? delay;

  Map<String, dynamic> add({double kg = 1, String date = _day}) {
    final activity = {
      'id': _nextId++,
      'category': 'water',
      'type': 'tap',
      'quantity': kg,
      'unit': 'litres',
      'co2_kg': kg,
      'date': date,
    };
    activities.insert(0, activity);
    return activity;
  }

  double get total =>
      activities.fold(0, (sum, a) => sum + (a['co2_kg'] as double));

  int count(String route) => requests.where((r) => r == route).length;

  Object? _handle(http.Request req) {
    final path = req.url.path;
    final body = req.body.isEmpty ? const {} : jsonDecode(req.body) as Map;
    final id = int.tryParse(path.split('/').last);
    switch ('${req.method} ${id == null ? path : path.replaceAll('/$id', '')}') {
      case 'POST /api/activities':
        return {'activity': add(kg: (body['quantity'] as num).toDouble())};
      case 'PATCH /api/activities':
        final activity = activities.firstWhere((a) => a['id'] == id);
        activity['quantity'] = (body['quantity'] as num).toDouble();
        activity['co2_kg'] = activity['quantity'];
        return {'activity': activity};
      case 'DELETE /api/activities':
        activities.removeWhere((a) => a['id'] == id);
        return {};
      case 'GET /api/activities':
        return {'activities': activities, 'total': activities.length};
      case 'GET /api/stats/dashboard':
        return {
          'summary': {
            'total_co2_kg': total,
            'by_category': {
              'water': {
                'co2_kg': total,
                'quantity': total,
                'entries': activities.length,
              },
            },
            'daily': [
              {'date': _day, 'co2_kg': total},
            ],
          },
          'score': {'eco_score': null, 'explanation': null},
          'recommendations': {'recommendations': <Object>[]},
          'compare': null,
        };
      case 'GET /api/achievements':
        return {
          'achievements': [
            {'code': 'goal_setter', 'earned': goals.isNotEmpty},
          ],
          'metrics': {'activities': activities.length},
        };
      case 'GET /api/goals':
        return goals;
      case 'POST /api/goals':
        final goal = {...body, 'id': _nextId++, 'status': 'active'};
        goals.add(goal.cast<String, dynamic>());
        return goal;
      case 'GET /api/activities/options':
        return {
          'categories': {
            'water': {
              'unit': 'litres',
              'types': ['tap'],
            },
          },
        };
      case 'GET /api/challenges':
        return {'challenges': <Object>[]};
      case 'GET /api/insights':
        return {'has_data': false};
      case 'GET /api/notifications':
        return {'notifications': <Object>[]};
    }
    return null;
  }

  late final api = ApiService(
    client: MockClient((req) async {
      final route = '${req.method} ${req.url.path}';
      requests.add(route);
      await delay?.call();
      if (refused.contains(route)) {
        return http.Response('{"error": "Not valid."}', 400);
      }
      // Encoded now: a held response keeps what was true at this moment.
      final answer = jsonEncode(_handle(req));
      await gates[route]?.future;
      if (dropped.remove(route)) throw http.ClientException('dropped');
      final failing = failures[route] ?? 0;
      if (failing > 0) {
        failures[route] = failing - 1;
        return http.Response('Gateway Timeout', 504);
      }
      return http.Response(
        answer,
        200,
        headers: const {'content-type': 'application/json'},
      );
    }),
  );
}

ActivityDraft _draft(double kg) => (
  category: 'water',
  type: 'tap',
  quantity: kg,
  unit: 'litres',
  date: _day,
);

void main() {
  late Backend backend;
  late BuildContext context;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    backend = Backend()
      ..add(kg: 1)
      ..add(kg: 2);
  });

  T read<T>() => context.read<T>();
  double shownTotal() =>
      (read<DashboardProvider>().summary!['total_co2_kg'] as num).toDouble();
  int shownEntries() =>
      ((read<DashboardProvider>().summary!['by_category'] as Map)['water']
              as Map)['entries']
          as int;
  List<Object?> shownIds() => [
    for (final a in read<HistoryProvider>().items) a['id'],
  ];

  Future<void> wait(WidgetTester tester, [int seconds = 1]) async {
    for (var i = 0; i < seconds * 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(900, 3600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider<ApiService>.value(value: backend.api),
          ChangeNotifierProvider(
            create: (_) => AuthProvider(backend.api)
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
    await wait(tester);
    context = tester.element(find.byType(Scaffold).first);
    expect(shownTotal(), 3);
  }

  /// The list, the totals and the achievements all agree with the server.
  void expectInSync() {
    expect(shownIds(), [for (final a in backend.activities) a['id']]);
    expect(read<HistoryProvider>().total, backend.activities.length);
    expect(shownTotal(), closeTo(backend.total, 0.001));
    expect(shownEntries(), backend.activities.length);
    expect(
      read<AchievementsProvider>().activityCount,
      backend.activities.length,
    );
  }

  group('a successful change', () {
    testWidgets('create, edit and delete reach the list and every total', (
      tester,
    ) async {
      await open(tester);
      final history = read<HistoryProvider>();

      unawaited(history.create(_draft(4)));
      await wait(tester);
      expect(backend.total, 7);
      expectInSync();
      expect(find.text('+4 kg').evaluate().length +
          find.text('+4.00 kg').evaluate().length, 1);

      unawaited(history.edit(3, _draft(10)));
      await wait(tester);
      expect(backend.total, 13);
      expectInSync();

      unawaited(history.delete(3));
      await wait(tester);
      expect(backend.total, 3);
      expectInSync();
    });

    testWidgets('moves the totals before the statistics are reloaded', (
      tester,
    ) async {
      await open(tester);
      final gate = backend.gates['GET /api/stats/dashboard'] = Completer();
      final history = read<HistoryProvider>();

      unawaited(history.create(_draft(4)));
      await wait(tester);
      expect((shownTotal(), shownEntries()), (7, 3));
      unawaited(history.edit(3, _draft(10)));
      await wait(tester);
      expect((shownTotal(), shownEntries()), (13, 3));
      unawaited(history.delete(1));
      await wait(tester);
      expect((shownTotal(), shownEntries()), (12, 2));

      gate.complete();
      await wait(tester);
      expectInSync();
    });

    testWidgets('asks for each statistic once', (tester) async {
      await open(tester);
      backend.requests.clear();
      unawaited(read<HistoryProvider>().create(_draft(4)));
      await wait(tester);
      expect(backend.requests, hasLength(7)); // the save and six statistics
      expect(backend.requests.toSet(), hasLength(7));
    });

    testWidgets('a goal updates the achievements it can unlock', (
      tester,
    ) async {
      await open(tester);
      expect(read<AchievementsProvider>().unlocked, 0);
      backend.requests.clear();
      unawaited(
        read<GoalsProvider>().create(
          title: 'Less',
          metric: 'co2',
          targetValue: 5,
        ),
      );
      await wait(tester);
      expect(read<AchievementsProvider>().unlocked, 1);
      expect(backend.requests, hasLength(3));
    });
  });

  group('when the server is struggling', () {
    testWidgets('a failed statistics request is retried on its own', (
      tester,
    ) async {
      await open(tester);
      backend.failures['GET /api/stats/dashboard'] = 1;
      backend.failures['GET /api/achievements'] = 1;
      unawaited(read<HistoryProvider>().create(_draft(4)));
      await wait(tester, 10);
      expectInSync();
      // The first screen load, the failure and one retry.
      expect(backend.count('GET /api/stats/dashboard'), 3);
      expect(backend.count('GET /api/insights'), 2);
    });

    testWidgets('retries stop, and opening a tab tries again', (tester) async {
      await open(tester);
      backend.failures['GET /api/achievements'] = 1000;
      unawaited(read<HistoryProvider>().create(_draft(4)));
      await wait(tester, 60);
      expect(backend.count('GET /api/achievements'), lessThanOrEqualTo(4));

      backend.failures.clear();
      await tester.tap(find.text('Analytics'));
      await wait(tester);
      expectInSync();
    });

    testWidgets('a create that was saved without a reply appears', (
      tester,
    ) async {
      await open(tester);
      backend.failures['POST /api/activities'] = 1;
      unawaited(read<HistoryProvider>().create(_draft(4)));
      await wait(tester);
      expect(backend.total, 7);
      expectInSync();
    });

    testWidgets('a create whose connection dropped appears and stays queued', (
      tester,
    ) async {
      await open(tester);
      backend.dropped.add('POST /api/activities');
      unawaited(read<HistoryProvider>().create(_draft(4)));
      await wait(tester);
      expectInSync();
      expect(await OfflineQueue.load(), hasLength(1));
    });

    testWidgets('an edit and a delete that went through are shown', (
      tester,
    ) async {
      await open(tester);
      backend.failures['PATCH /api/activities/1'] = 1;
      unawaited(read<HistoryProvider>().edit(1, _draft(9)));
      await wait(tester);
      expect(backend.total, 11);
      expectInSync();

      backend.failures['DELETE /api/activities/1'] = 1;
      unawaited(read<HistoryProvider>().delete(1));
      await wait(tester);
      expect(backend.total, 2);
      expectInSync();
    });

    testWidgets('one hanging request does not hold back the others', (
      tester,
    ) async {
      await open(tester);
      final gate = backend.gates['GET /api/insights'] = Completer();
      unawaited(read<HistoryProvider>().create(_draft(4)));
      await wait(tester);
      unawaited(read<HistoryProvider>().create(_draft(5)));
      await wait(tester);
      expectInSync();
      gate.complete();
      await wait(tester);
    });
  });

  group('races', () {
    testWidgets('several quick changes end in the right state', (tester) async {
      await open(tester);
      final history = read<HistoryProvider>();
      unawaited(history.create(_draft(4)));
      unawaited(history.create(_draft(5)));
      unawaited(history.delete(1));
      unawaited(history.edit(2, _draft(6)));
      unawaited(history.edit(2, _draft(7)));
      await wait(tester);
      expect(backend.total, 16);
      expectInSync();
      // One reload when the first change lands and one after the last.
      expect(backend.count('GET /api/insights'), lessThanOrEqualTo(4));
    });

    testWidgets('statistics read before a change never replace it', (
      tester,
    ) async {
      await open(tester);
      final gate = backend.gates['GET /api/stats/dashboard'] = Completer();
      unawaited(read<DashboardProvider>().load()); // reads a total of 3
      await wait(tester);
      unawaited(read<HistoryProvider>().create(_draft(4)));
      await wait(tester);
      final seen = <double>{};
      read<DashboardProvider>().addListener(() => seen.add(shownTotal()));
      gate.complete();
      await wait(tester);
      expect(seen, {7});
      expectInSync();
    });
  });

  testWidgets('a refused change is undone and leaves the totals alone', (
    tester,
  ) async {
    await open(tester);
    final history = read<HistoryProvider>();
    backend.refused.addAll([
      'POST /api/activities',
      'PATCH /api/activities/1',
      'DELETE /api/activities/2',
    ]);
    backend.requests.clear();
    final results = [
      history.create(_draft(4)).then((r) => r.error),
      history.edit(1, _draft(9)).then((r) => r.error),
      history.delete(2),
    ];
    expect(shownIds(), [isNegative, 1]); // shown at once
    await wait(tester);
    expect(await Future.wait(results), everyElement(isNotNull));
    expect(backend.total, 3);
    expectInSync();
    expect(history.items.last['co2_kg'], 1);
    expect(backend.requests, hasLength(3)); // nothing changed, nothing to load
  });

  testWidgets('switching tabs is free while data is fresh, on every tab', (
    tester,
  ) async {
    await open(tester);
    unawaited(read<HistoryProvider>().create(_draft(4)));
    await wait(tester);
    backend.requests.clear();
    for (final tab in ['Analytics', 'Insights', 'Goals', 'You', 'Home']) {
      await tester.tap(find.text(tab).last);
      await wait(tester);
      expectInSync();
    }
    expect(backend.requests, isEmpty);
  });

  testWidgets('returning to the app reloads what had failed', (tester) async {
    await open(tester);
    backend.failures['GET /api/stats/dashboard'] = 3; // more than the retries
    unawaited(read<HistoryProvider>().create(_draft(4)));
    await wait(tester, 12);
    expect(read<DashboardProvider>().error, isNotNull);
    expect(shownTotal(), 7); // already moved by the change itself

    backend.requests.clear();
    final binding = tester.binding;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await wait(tester);
    expectInSync();
    expect(backend.requests, ['GET /api/stats/dashboard']);
  });

  testWidgets('pull to refresh and logging out midway are safe', (
    tester,
  ) async {
    await open(tester);
    backend.add(kg: 5); // from another device
    final gate = backend.gates['GET /api/insights'] = Completer();
    unawaited(read<DerivedDataRefresher>().refresh());
    await wait(tester);
    expectInSync();
    backend.failures['GET /api/insights'] = 1;
    unawaited(read<HistoryProvider>().create(_draft(4)));
    await tester.pumpWidget(const SizedBox()); // the shell is gone
    gate.complete();
    await wait(tester, 10); // would throw if anything were still used
  });

  test('data is reloaded when opened after a while, not before', () async {
    var now = DateTime(2026);
    var loads = 0;
    final refresher = DerivedDataRefresher([
      RefreshSource(() async => loads++, failed: () => false),
    ], now: () => now);
    now = now.add(const Duration(seconds: 299));
    await refresher.ensureFresh();
    expect(loads, 0);
    now = now.add(const Duration(seconds: 1));
    await refresher.ensureFresh();
    await refresher.ensureFresh();
    expect(loads, 1);
  });

  group('a server that answers one request at a time', () {
    /// Every request takes a second and waits for all those sent before it.
    void makeSlow(Backend backend) {
      var last = Future<void>.value();
      backend.delay = () =>
          last = last.then((_) => Future.delayed(const Duration(seconds: 1)));
    }

    testWidgets('does not make a save wait for a refresh', (tester) async {
      await open(tester);
      makeSlow(backend);
      unawaited(read<DerivedDataRefresher>().refresh()); // seven requests
      await tester.pump(const Duration(milliseconds: 100));
      unawaited(read<HistoryProvider>().create(_draft(4)));
      await wait(tester, 4); // two reads were on their way, then the save
      expect(read<HistoryProvider>().items.first['pending'], isNull);
      expect(shownTotal(), 7);
      await wait(tester, 20);
      expectInSync();
    });

    testWidgets('still opens the form at once', (tester) async {
      await open(tester);
      final gate = backend.gates['GET /api/insights'] = Completer();
      backend.gates['GET /api/goals'] = gate;
      unawaited(read<InsightsProvider>().load());
      unawaited(read<GoalsProvider>().load()); // both read slots are taken
      final options = backend.api.request(
        'GET',
        '/api/activities/options',
        auth: false,
      );
      await wait(tester);
      expect(backend.count('GET /api/activities/options'), 1);
      gate.complete();
      await options;
    });
  });

  testWidgets('a "not saved" message goes once a later save works', (
    tester,
  ) async {
    await open(tester);
    Future<void> log() async {
      await tester.tap(find.text('Log Action'));
      await wait(tester);
      await tester.tap(find.text('Save Activity'));
      await wait(tester);
    }

    backend.refused.add('POST /api/activities');
    await log();
    await wait(tester, 10);
    expect(find.textContaining('was not saved'), findsOneWidget);
    backend.refused.clear();
    await log();
    expect(find.textContaining('was not saved'), findsNothing);
    expectInSync();
  });

  group('while a save is on its way', () {
    testWidgets('the totals already include it', (tester) async {
      await open(tester);
      final history = read<HistoryProvider>();
      final gate = Completer<void>();
      for (final route in [
        'POST /api/activities',
        'PATCH /api/activities/1',
        'DELETE /api/activities/2',
      ]) {
        backend.gates[route] = gate;
      }
      unawaited(history.create(_draft(4)));
      expect((shownTotal(), shownEntries()), (7, 3));
      unawaited(history.edit(1, _draft(9)));
      unawaited(history.edit(1, _draft(10)));
      expect((shownTotal(), shownEntries()), (16, 3));
      unawaited(history.delete(2));
      expect((shownTotal(), shownEntries()), (14, 2));
      await tester.pump();
      expect(find.textContaining('14'), findsWidgets);

      gate.complete();
      for (var frame = 0; frame < 20; frame++) {
        await tester.pump(const Duration(milliseconds: 50));
        expect(shownTotal(), 14, reason: 'frame $frame'); // never flickers
      }
      expect(backend.total, 14);
      expectInSync();
    });

    testWidgets('a refusal puts only that change back', (tester) async {
      await open(tester);
      final history = read<HistoryProvider>();
      backend.refused.add('DELETE /api/activities/2');
      final gate = backend.gates['POST /api/activities'] = Completer();
      unawaited(history.create(_draft(4)));
      unawaited(history.delete(2));
      expect(shownTotal(), 5);
      await wait(tester);
      expect((shownTotal(), shownEntries()), (7, 3));
      gate.complete();
      await wait(tester);
      expectInSync();
    });

    testWidgets('an unfamiliar type counts now and weighs in later', (
      tester,
    ) async {
      await open(tester);
      final gate = backend.gates['POST /api/activities'] = Completer();
      unawaited(
        read<HistoryProvider>().create((
          category: 'water',
          type: 'bottled',
          quantity: 4,
          unit: 'litres',
          date: _day,
        )),
      );
      expect((shownTotal(), shownEntries()), (3, 3));
      gate.complete();
      await wait(tester);
      expectInSync();
    });
  });
}
