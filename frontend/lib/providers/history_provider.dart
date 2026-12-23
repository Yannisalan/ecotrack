import 'dart:async';

import '../services/activity_api.dart';
import '../services/api_service.dart';
import '../services/error_messages.dart';
import '../services/offline.dart';
import '../services/optimistic_list.dart';
import 'safe_notifier.dart';

/// What the user entered for one activity.
typedef ActivityDraft = ({
  String category,
  String type,
  double quantity,
  String? unit,
  String date,
});

class HistoryProvider extends SafeNotifier {
  final ApiService api;
  HistoryProvider(this.api);

  static const pageSize = 20;

  late final _list = OptimisticList(notifyListeners);

  String? category; // null = all categories
  int total = 0;
  bool loading = false;
  bool loadingMore = false;
  String? error;

  /// Rows received from the server; the offset of the next page.
  int _loaded = 0;
  int _requestId = 0;

  List<Map<String, dynamic>> get items => _list.items;
  bool get hasMore => _loaded < total;

  Future<void> load() async {
    final id = ++_requestId;
    loading = true;
    error = null;
    notifyListeners();
    try {
      while (true) {
        final revision = _list.revision;
        final data = await api.listActivities(
          category: category,
          limit: pageSize,
          offset: 0,
        );
        if (id != _requestId) return;
        final loaded = (data['activities'] as List)
            .cast<Map<String, dynamic>>();
        // Ask again if a change was confirmed while this was in flight.
        if (!_list.replace(loaded, ifRevision: revision)) continue;
        _loaded = loaded.length;
        total = (data['total'] as num).toInt();
        break;
      }
    } on ApiException catch (e) {
      if (id != _requestId) return;
      error = friendlyError(e);
    }
    loading = false;
    notifyListeners();
  }

  Future<void> loadMore() async {
    if (loading || loadingMore || !hasMore) return;
    final id = _requestId;
    loadingMore = true;
    notifyListeners();
    try {
      final data = await api.listActivities(
        category: category,
        limit: pageSize,
        offset: _loaded,
      );
      if (id == _requestId) {
        final more = (data['activities'] as List).cast<Map<String, dynamic>>();
        _list.append(more);
        _loaded += more.length;
        total = (data['total'] as num).toInt();
      }
    } on ApiException catch (e) {
      if (id == _requestId) error = friendlyError(e);
    }
    loadingMore = false;
    notifyListeners();
  }

  Future<void> setCategory(String? value) async {
    if (value == category) return;
    category = value;
    await load();
  }

  /// Shows the entry immediately and saves it in the background. [queued] is
  /// true when the device is offline and it was stored for a later sync. On an
  /// error the entry has been taken back out of the list.
  Future<({bool queued, String? error})> create(ActivityDraft draft) async {
    final preview = {'id': _list.temporaryId(), ..._preview(draft)};
    try {
      final saved = await _list.mutate(
        preview: (items) => _place(items, preview),
        request: () => createActivityOrQueue(
          api,
          category: draft.category,
          type: draft.type,
          quantity: draft.quantity,
          date: draft.date,
        ),
        confirm: (items, activity) {
          if (activity == null) return items;
          _resize(1);
          return _place(items, activity);
        },
      );
      return (queued: saved == null, error: null);
    } on ApiException catch (e) {
      return (queued: false, error: friendlyError(e));
    }
  }

  /// Shows the edit immediately. Returns the saved activity, or an error after
  /// the previous values are back.
  Future<({Map<String, dynamic>? activity, String? error})> edit(
    int id,
    ActivityDraft draft,
  ) async {
    try {
      final saved = await _list.mutate(
        key: id,
        preview: (items) => _replace(items, id, _preview(draft)),
        request: () => api.updateActivity(
          id,
          category: draft.category,
          type: draft.type,
          quantity: draft.quantity,
          date: draft.date,
        ),
        confirm: (items, activity) => _replace(items, id, activity),
      );
      return (activity: saved, error: null);
    } on ApiException catch (e) {
      return (activity: null, error: _failed(e));
    }
  }

  /// Hides the entry immediately. Returns null on success, or an error message
  /// after the entry is back in the list.
  Future<String?> delete(int id) async {
    try {
      await _list.mutate(
        key: id,
        preview: (items) => withoutId(items, id),
        request: () => deleteIfPresent(() => api.deleteActivity(id)),
        confirm: (items, _) {
          _resize(-1);
          return withoutId(items, id);
        },
      );
      return null;
    } on ApiException catch (e) {
      return _failed(e);
    }
  }

  String _failed(ApiException e) {
    // After a timeout the server may have applied the change anyway, so check
    // instead of trusting the rolled-back list.
    if (e.isNetworkError) unawaited(load());
    return friendlyError(e);
  }

  void _resize(int by) {
    total = total + by < 0 ? 0 : total + by;
    _loaded = _loaded + by < 0 ? 0 : _loaded + by;
  }

  /// `pending` marks a row the server has not confirmed. It only ever exists
  /// in a preview, so it disappears with it.
  static Map<String, dynamic> _preview(ActivityDraft draft) => {
    'pending': true,
    'category': draft.category,
    'type': draft.type,
    'quantity': draft.quantity,
    'unit': draft.unit,
    'date': draft.date,
  };

  List<Map<String, dynamic>> _replace(
    List<Map<String, dynamic>> items,
    int id,
    Map<String, dynamic> values,
  ) {
    for (final item in items) {
      if (item['id'] == id) return _place(items, {...item, ...values});
    }
    return items;
  }

  /// Puts [item] where the server would list it: newest date first, and first
  /// among entries of the same day. Leaves it out if it does not match the
  /// current filter.
  List<Map<String, dynamic>> _place(
    List<Map<String, dynamic>> items,
    Map<String, dynamic> item,
  ) {
    final current = items.indexWhere((other) => other['id'] == item['id']);
    if (current >= 0 &&
        items[current]['date'] == item['date'] &&
        _matches(item)) {
      return [...items]..[current] = item;
    }
    final others = withoutId(items, item['id'] as int);
    if (!_matches(item)) return others;
    final date = item['date'] as String;
    final index = others.indexWhere(
      (other) => (other['date'] as String).compareTo(date) <= 0,
    );
    return others..insert(index < 0 ? others.length : index, item);
  }

  bool _matches(Map<String, dynamic> item) =>
      category == null || item['category'] == category;
}
