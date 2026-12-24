import 'dart:async';

import '../services/activity_api.dart';
import '../services/api_service.dart';
import '../services/error_messages.dart';
import '../services/offline.dart';
import '../services/optimistic_list.dart';
import 'safe_notifier.dart';

/// A confirmed change to one activity: [before] is null for a new one, [after]
/// for a deleted one.
typedef ActivityChange = ({
  Map<String, dynamic>? before,
  Map<String, dynamic>? after,
});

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

  /// Called whenever activities changed on the server, whoever asked for it,
  /// so that data computed from them can follow. The argument is null when it
  /// is not known what changed.
  void Function(ActivityChange? change)? onChanged;

  /// Called when a change is shown before the server has confirmed it. The
  /// CO2 of a new amount is an estimate. The returned function takes the
  /// change back, and is called once the outcome is known.
  void Function() Function(ActivityChange change)? onPending;

  /// Reloads this list after a request whose outcome is unknown. Replaceable
  /// so that a failed reload can be retried.
  late Future<void> Function() reload = load;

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

  /// A request may have changed something without our knowing. Settled by the
  /// next successful load.
  bool _outcomeUnknown = false;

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
      if (_outcomeUnknown) {
        _outcomeUnknown = false;
        _changed(null);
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
  /// error the entry has been taken back out of the list; [uncertain] then says
  /// that it may have been saved after all. Pass [resend] to try such an entry
  /// again, so that the server does not count it twice.
  Future<({bool queued, String? error, bool uncertain})> create(
    ActivityDraft draft, {
    bool resend = false,
  }) async {
    final preview = {'id': _list.temporaryId(), ..._preview(draft)};
    ActivityChange? change;
    // Without an estimate at least the number of entries is right.
    final settle = onPending?.call((
      before: null,
      after: {'co2_kg': 0, ...preview},
    ));
    try {
      final saved = await _list.mutate(
        preview: (items) => _place(items, preview),
        request: () => createActivityOrQueue(
          api,
          category: draft.category,
          type: draft.type,
          quantity: draft.quantity,
          date: draft.date,
          resend: resend,
        ),
        confirm: (items, activity) {
          if (activity == null) return items;
          final known = _find(items, activity['id'] as int);
          if (known == null) _resize(1);
          change = (before: known, after: activity);
          return _place(items, activity);
        },
      );
      settle?.call();
      if (saved == null) {
        _checkServer(); // the connection may have dropped after it was saved
      } else {
        _changed(change);
      }
      return (queued: saved == null, error: null, uncertain: false);
    } on ApiException catch (e) {
      settle?.call();
      return (queued: false, error: _failed(e), uncertain: e.outcomeUnknown);
    }
  }

  /// Shows the edit immediately. Returns the saved activity, or an error after
  /// the previous values are back.
  Future<({Map<String, dynamic>? activity, String? error})> edit(
    int id,
    ActivityDraft draft,
  ) async {
    Map<String, dynamic>? before;
    final shown = _find(items, id);
    final preview = _preview(draft);
    final settle = shown == null || preview['co2_kg'] == null
        ? null
        : onPending?.call((before: shown, after: {...shown, ...preview}));
    try {
      final saved = await _list.mutate(
        key: id,
        preview: (items) => _replace(items, id, preview),
        request: () => api.updateActivity(
          id,
          category: draft.category,
          type: draft.type,
          quantity: draft.quantity,
          date: draft.date,
        ),
        confirm: (items, activity) {
          before = _find(items, id);
          return _replace(items, id, activity);
        },
      );
      settle?.call();
      _changed(before == null ? null : (before: before, after: saved));
      return (activity: saved, error: null);
    } on ApiException catch (e) {
      settle?.call();
      return (activity: null, error: _failed(e));
    }
  }

  /// Hides the entry immediately. Returns null on success, or an error message
  /// after the entry is back in the list.
  Future<String?> delete(int id) async {
    Map<String, dynamic>? before;
    final shown = _find(items, id);
    final settle = shown == null
        ? null
        : onPending?.call((before: shown, after: null));
    try {
      await _list.mutate(
        key: id,
        preview: (items) => withoutId(items, id),
        request: () => deleteIfPresent(() => api.deleteActivity(id)),
        confirm: (items, _) {
          before = _find(items, id);
          _resize(-1);
          return withoutId(items, id);
        },
      );
      settle?.call();
      _changed(before == null ? null : (before: before, after: null));
      return null;
    } on ApiException catch (e) {
      settle?.call();
      return _failed(e);
    }
  }

  String _failed(ApiException e) {
    // The server may have applied the change anyway, so check instead of
    // trusting the rolled-back list.
    if (e.outcomeUnknown) _checkServer();
    return friendlyError(e);
  }

  void _checkServer() {
    if (isDisposed) return;
    _outcomeUnknown = true;
    unawaited(reload());
  }

  void _changed(ActivityChange? change) {
    if (!isDisposed) onChanged?.call(change);
  }

  static Map<String, dynamic>? _find(List<Map<String, dynamic>> items, int id) =>
      items.where((item) => item['id'] == id).firstOrNull;

  void _resize(int by) {
    total = total + by < 0 ? 0 : total + by;
    _loaded = _loaded + by < 0 ? 0 : _loaded + by;
  }

  /// `pending` marks a row the server has not confirmed. It only ever exists
  /// in a preview, so it disappears with it.
  Map<String, dynamic> _preview(ActivityDraft draft) => {
    'pending': true,
    'co2_kg': ?_estimate(draft),
    'category': draft.category,
    'type': draft.type,
    'quantity': draft.quantity,
    'unit': draft.unit,
    'date': draft.date,
  };

  /// CO2 is proportional to the amount, so another entry of the same type tells
  /// what this one will be. Null when there is none to go by.
  double? _estimate(ActivityDraft draft) {
    for (final item in items) {
      final quantity = item['quantity'] as num? ?? 0;
      final kg = item['co2_kg'] as num?;
      if (item['category'] == draft.category &&
          item['type'] == draft.type &&
          quantity > 0 &&
          kg != null) {
        return kg / quantity * draft.quantity;
      }
    }
    return null;
  }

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
