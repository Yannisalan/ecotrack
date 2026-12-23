import 'dart:async';

import '../services/api_service.dart';
import '../services/error_messages.dart';
import '../services/goals_api.dart';
import '../services/optimistic_list.dart';
import 'safe_notifier.dart';

class GoalsProvider extends SafeNotifier {
  final ApiService api;
  GoalsProvider(this.api);

  /// Called after a change that may affect data outside this provider.
  void Function()? onChanged;

  late final _list = OptimisticList(notifyListeners);
  bool loading = false;
  String? error;

  int _requestId = 0;

  List<Map<String, dynamic>> get goals => _list.items;

  List<Map<String, dynamic>> _withStatus(String status) =>
      goals.where((g) => g['status'] == status).toList();

  List<Map<String, dynamic>> get active => _withStatus('active');
  List<Map<String, dynamic>> get completed => _withStatus('completed');
  List<Map<String, dynamic>> get expired => _withStatus('expired');

  Future<void> load() async {
    final id = ++_requestId;
    loading = true;
    error = null;
    notifyListeners();
    try {
      while (true) {
        final revision = _list.revision;
        final loaded = await api.listGoals();
        if (id != _requestId) return; // a newer load replaced this one
        // Ask again if a change was confirmed while this was in flight.
        if (_list.replace(loaded, ifRevision: revision)) break;
      }
    } on ApiException catch (e) {
      if (id != _requestId) return;
      error = friendlyError(e);
    }
    loading = false;
    notifyListeners();
  }

  /// Shows the goal immediately. Returns null once saved, or an error message
  /// after the goal has been taken back out of the list.
  Future<String?> create({
    required String title,
    required String metric,
    required double targetValue,
    String? unit,
    String? endDate,
  }) {
    final draft = <String, dynamic>{
      'id': _list.temporaryId(),
      'title': title,
      'metric': metric,
      'target_value': targetValue,
      'current_value': 0,
      'progress': 0.0,
      'unit': unit,
      'end_date': endDate,
      'direction': const {'transport', 'activities'}.contains(metric)
          ? 'at_least'
          : 'at_most',
      'status': 'active',
    };
    return _run(
      () => _list.mutate<Map<String, dynamic>>(
        preview: (goals) => [...goals, draft],
        request: () => api.createGoal(
          title: title,
          metric: metric,
          targetValue: targetValue,
          unit: unit,
          endDate: endDate,
        ),
        confirm: (goals, goal) => [
          ...withoutId(goals, (goal['id'] as num).toInt()),
          goal,
        ],
      ),
    );
  }

  Future<String?> update(int id, Map<String, dynamic> patch) => _run(
    () => _list.mutate<Map<String, dynamic>>(
      key: id,
      preview: (goals) => patchId(goals, id, patch),
      request: () => api.updateGoal(id, patch),
      confirm: (goals, goal) => patchId(goals, id, goal),
    ),
  );

  Future<String?> remove(int id) => _run(
    () => _list.mutate(
      key: id,
      preview: (goals) => withoutId(goals, id),
      request: () => deleteIfPresent(() => api.deleteGoal(id)),
      confirm: (goals, _) => withoutId(goals, id),
    ),
  );

  void _changed() {
    if (!isDisposed) onChanged?.call();
  }

  Future<String?> _run(Future<void> Function() mutation) async {
    try {
      await mutation();
      _changed();
      return null;
    } on ApiException catch (e) {
      // The server may have applied the change anyway, so check instead of
      // trusting the rolled-back list.
      if (e.outcomeUnknown) {
        unawaited(load());
        _changed();
      }
      return friendlyError(e);
    }
  }
}
