import 'dart:async';

import '../services/api_service.dart';
import '../services/error_messages.dart';
import '../services/notifications_api.dart';
import '../services/optimistic_list.dart';
import 'safe_notifier.dart';

class NotificationsProvider extends SafeNotifier {
  final ApiService api;
  NotificationsProvider(this.api);

  late final _list = OptimisticList(notifyListeners);

  bool loading = false;
  String? error;

  // The preferences are one record, held as a single-item list with this id.
  static const _preferencesId = 0;
  late final _preferences = OptimisticList(notifyListeners);
  bool preferencesLoading = false;
  String? preferencesError;

  int _requestId = 0;

  List<Map<String, dynamic>> get items => _list.items;
  int get unread => items.where((n) => n['read'] != true).length;
  Map<String, dynamic>? get preferences => _preferences.items.firstOrNull;

  Future<void> load() async {
    final id = ++_requestId;
    loading = true;
    error = null;
    notifyListeners();
    try {
      while (true) {
        final revision = _list.revision;
        final data = await api.getNotifications();
        if (id != _requestId) return;
        final loaded = (data['notifications'] as List? ?? const [])
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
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

  /// The mutations below show their effect immediately. Each returns null on
  /// success, or an error message after the change has been undone.
  Future<String?> markRead(int id) async {
    if (!items.any((n) => n['id'] == id && n['read'] != true)) return null;
    List<Map<String, dynamic>> read(List<Map<String, dynamic>> all) =>
        patchId(all, id, const {'read': true});
    return _run(
      () => _list.mutate(
        key: id,
        preview: read,
        request: () => api.markNotificationRead(id),
        confirm: (all, _) => read(all),
      ),
    );
  }

  Future<String?> markAllRead() async {
    if (unread == 0) return null;
    List<Map<String, dynamic>> read(List<Map<String, dynamic>> all) => [
      for (final n in all) {...n, 'read': true},
    ];
    return _run(
      () => _list.mutate(
        preview: read,
        request: api.markAllNotificationsRead,
        confirm: (all, _) => read(all),
      ),
    );
  }

  Future<String?> dismiss(int id) async {
    if (!items.any((n) => n['id'] == id)) return null;
    return _run(
      () => _list.mutate(
        key: id,
        preview: (all) => withoutId(all, id),
        request: () => deleteIfPresent(() => api.deleteNotification(id)),
        confirm: (all, _) => withoutId(all, id),
      ),
    );
  }

  Future<String?> _run(Future<void> Function() mutation) async {
    try {
      await mutation();
      return null;
    } on ApiException catch (e) {
      // After a timeout the server may have applied the change anyway.
      if (e.isNetworkError) unawaited(load());
      return friendlyError(e);
    }
  }

  Map<String, dynamic> _preferencesFrom(Map<String, dynamic> data) => {
    ...Map<String, dynamic>.from(data['preferences'] as Map? ?? const {}),
    'id': _preferencesId,
  };

  Future<void> loadPreferences() async {
    preferencesLoading = true;
    preferencesError = null;
    notifyListeners();
    try {
      final revision = _preferences.revision;
      final data = await api.getNotificationPreferences();
      // If a switch was saved meanwhile, what is shown is already newer.
      _preferences.replace([_preferencesFrom(data)], ifRevision: revision);
    } on ApiException catch (e) {
      preferencesError = friendlyError(e);
    }
    preferencesLoading = false;
    notifyListeners();
  }

  /// Saves one switch. Requests go out one at a time, and only the changed
  /// value is taken from the response, so flipping several switches quickly
  /// cannot revert any of them.
  Future<bool> updatePreference(String key, Object value) async {
    preferencesError = null;
    try {
      await _preferences.mutate(
        key: _preferencesId,
        preview: (all) => patchId(all, _preferencesId, {key: value}),
        request: () => api.updateNotificationPreferences({key: value}),
        confirm: (all, data) {
          final saved = _preferencesFrom(data);
          return all.isEmpty
              ? [saved]
              : patchId(all, _preferencesId, {key: saved[key] ?? value});
        },
      );
      return true;
    } on ApiException catch (e) {
      preferencesError = friendlyError(e);
      notifyListeners();
      return false;
    }
  }
}
