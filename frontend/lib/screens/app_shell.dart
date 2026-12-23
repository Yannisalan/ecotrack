import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/achievements_provider.dart';
import '../providers/challenges_provider.dart';
import '../providers/dashboard_provider.dart';
import '../providers/goals_provider.dart';
import '../providers/history_provider.dart';
import '../providers/insights_provider.dart';
import '../providers/notifications_provider.dart';
import '../providers/offline_provider.dart';
import '../services/api_service.dart';
import '../services/derived_data.dart';
import '../widgets/app_header.dart';
import '../widgets/bottom_nav.dart';
import '../widgets/eco_widgets.dart';
import 'analytics_screen.dart';
import 'goals_screen.dart';
import 'home_screen.dart';
import 'log_activity_sheet.dart';
import 'notifications_screen.dart';
import 'profile_screen.dart';
import 'recommendations_screen.dart';

/// Signature for the shared "log an activity" flow, exposed to tab screens so
/// a save refreshes the dashboard and the streak in one place.
typedef LogActionHandler = Future<void> Function({String? category});

const _subtitles = [
  'Overview',
  'Analytics',
  'Insights & Habits',
  'Eco Goals',
  'Profile & Settings',
];

class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  int _index = 0;

  /// Tabs opened so far. The others are not built, so they cost nothing until
  /// they are needed; once built, a tab keeps its state.
  final Set<int> _opened = {0};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadInitial());
  }

  /// Loads what the first screen shows, then the data behind the other tabs so
  /// that opening one does not have to wait.
  Future<void> _loadInitial() async {
    final goals = context.read<GoalsProvider>();
    final insights = context.read<InsightsProvider>();
    await Future.wait([
      context.read<DashboardProvider>().load(),
      context.read<HistoryProvider>().load(),
      context.read<AchievementsProvider>().load(),
      context.read<ChallengesProvider>().load(),
      context.read<NotificationsProvider>().load(),
      context.read<OfflineProvider>().refreshCount(),
    ]);
    if (!mounted) return;
    await Future.wait([goals.load(), insights.load()]);
  }

  void _openTab(int index) => setState(() {
    _index = index;
    _opened.add(index);
  });

  Future<void> _logActivity({String? category}) async {
    final draft = await showLogActivitySheet(context, category: category);
    if (draft != null && mounted) await _saveActivity(draft);
  }

  Future<void> _saveActivity(ActivityDraft draft) async {
    if (!mounted) return; // "Retry" can outlive the screen
    final derived = context.read<DerivedDataRefresher>();
    final offline = context.read<OfflineProvider>();
    final (:queued, :error) = await context.read<HistoryProvider>().create(
      draft,
    );
    if (error != null) {
      if (!mounted) return;
      ecoSnack(
        context,
        'Your activity was not saved. $error',
        error: true,
        onRetry: () => _saveActivity(draft),
      );
    } else if (queued) {
      await offline.refreshCount();
      if (!mounted) return;
      ecoSnack(context, 'Saved offline — will sync when you are back online.');
    } else {
      await derived.refresh();
    }
  }

  // Kept as instances: switching tabs then does not rebuild the tab contents.
  late final List<Widget> _tabs = [
    HomeScreen(onLogAction: _logActivity),
    const AnalyticsScreen(),
    RecommendationsScreen(onLogAction: _logActivity),
    const GoalsScreen(),
    const ProfileScreen(),
  ];

  Future<void> _openNotifications() async {
    final provider = context.read<NotificationsProvider>();
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ChangeNotifierProvider.value(
          value: provider,
          child: const NotificationsScreen(),
        ),
      ),
    );
    if (mounted) await provider.load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Column(
        children: [
          // Its own builder, so a new count does not rebuild every tab.
          Builder(
            builder: (context) => AppHeader(
              subtitle: _subtitles[_index],
              streak: context.select<AchievementsProvider, int>(
                (a) => a.currentStreak,
              ),
              unread: context.select<NotificationsProvider, int>(
                (n) => n.unread,
              ),
              onNotificationsTap: _openNotifications,
              onProfileTap: () => _openTab(4),
            ),
          ),
          Expanded(
            child: IndexedStack(
              index: _index,
              children: [
                for (final (i, tab) in _tabs.indexed)
                  if (_opened.contains(i)) tab else const SizedBox.shrink(),
              ],
            ),
          ),
        ],
      ),
      floatingActionButton: LogActionFab(onTap: () => _logActivity()),
      floatingActionButtonLocation: FloatingActionButtonLocation.endFloat,
      bottomNavigationBar: EcoBottomNav(
        index: _index,
        onChanged: _openTab,
      ),
    );
  }
}

/// Wraps the shell with the shared dashboard + goals state.
class AppShellProviders extends StatelessWidget {
  const AppShellProviders({super.key});

  @override
  Widget build(BuildContext context) {
    final api = context.read<ApiService>();
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<DashboardProvider>(
          create: (_) => DashboardProvider(api),
        ),
        ChangeNotifierProvider<HistoryProvider>(
          create: (_) => HistoryProvider(api),
        ),
        ChangeNotifierProvider<GoalsProvider>(
          create: (_) => GoalsProvider(api),
        ),
        ChangeNotifierProvider<AchievementsProvider>(
          create: (_) => AchievementsProvider(api),
        ),
        ChangeNotifierProvider<ChallengesProvider>(
          create: (_) => ChallengesProvider(api),
        ),
        ChangeNotifierProvider<InsightsProvider>(
          create: (_) => InsightsProvider(api),
        ),
        ChangeNotifierProvider<NotificationsProvider>(
          create: (_) => NotificationsProvider(api),
        ),
        ChangeNotifierProvider<OfflineProvider>(
          create: (_) => OfflineProvider(api),
        ),
        Provider<DerivedDataRefresher>(
          create: (context) => DerivedDataRefresher([
            context.read<DashboardProvider>().load,
            context.read<AchievementsProvider>().load,
            context.read<ChallengesProvider>().load,
            context.read<NotificationsProvider>().load,
            context.read<GoalsProvider>().load,
            context.read<InsightsProvider>().load,
          ]),
        ),
      ],
      child: const AppShell(),
    );
  }
}
