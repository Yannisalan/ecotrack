import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/activity_api.dart';
import '../services/api_service.dart';
import '../services/error_messages.dart';

/// A local queue for activities logged while offline. Backed by
/// SharedPreferences so it survives app restarts and needs no native plugin.
class OfflineQueue {
  static const _key = 'offline_activity_queue';

  /// A transport failure (offline/timeout) carries no HTTP status code, so it
  /// is detected structurally rather than by matching the wording of the
  /// message. This keeps the queue behaviour correct regardless of how the
  /// friendly text is phrased.
  static bool isNetworkError(ApiException e) {
    if (e.statusCode != null) return false;
    return e.isNetworkError;
  }

  static Future<List<Map<String, dynamic>>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = jsonDecode(raw) as List;
      return list.cast<Map<String, dynamic>>();
    } catch (_) {
      return [];
    }
  }

  static Future<void> _save(List<Map<String, dynamic>> items) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, jsonEncode(items));
  }

  /// Reads and rewrites happen one at a time, so an entry added during a sync
  /// is never overwritten.
  static Future<void> _lastWrite = Future.value();

  static Future<void> _update(
    List<Map<String, dynamic>> Function(List<Map<String, dynamic>>) change,
  ) {
    final write = _lastWrite.then((_) async => _save(change(await load())));
    _lastWrite = write.catchError((_) {});
    return write;
  }

  /// [owner] is the signed-in user. The queue is shared by everyone who uses
  /// this device, and an entry must only ever be sent to its owner's account.
  static Future<void> add(Map<String, dynamic> item, {int? owner}) =>
      _update((items) => [...items, {...item, 'owner': ?owner}]);

  static Future<void> clear() => _update((_) => const []);

  /// Queued entries that belong to [userId]. Entries saved before owners were
  /// recorded have none and count as the current user's.
  static Future<List<Map<String, dynamic>>> pendingFor(int? userId) async => [
    for (final item in await load())
      if (item['owner'] == null || item['owner'] == userId) item,
  ];

  static const _batchSize = 50;

  /// Sends the user's queued entries in batches. Returns how many left the
  /// queue. An entry the server rejects as invalid is dropped so it cannot
  /// block the rest; if a whole request fails, everything in it stays queued.
  static Future<int> flush(ApiService api) async {
    var synced = 0;
    while (true) {
      final batch = (await pendingFor(api.userId)).take(_batchSize).toList();
      if (batch.isEmpty) return synced;
      try {
        final results = await api.createActivities([
          for (final item in batch) {...item}..remove('owner'),
        ]);
        for (final result in results.where((r) => r['ok'] != true)) {
          logTechnicalError('offline entry rejected', result['error'] ?? '');
        }
      } on ApiException catch (e, st) {
        logTechnicalError('offline sync', e, st);
        return synced;
      }
      final sent = batch.map(jsonEncode).toList();
      await _update(
        (items) => [
          for (final item in items)
            if (!sent.remove(jsonEncode(item))) item,
        ],
      );
      synced += batch.length;
    }
  }
}

/// Create an activity, falling back to the offline queue on network failure.
/// Returns the created activity, or null when it was queued offline.
Future<Map<String, dynamic>?> createActivityOrQueue(
  ApiService api, {
  required String category,
  required String type,
  required double quantity,
  required String date,
  bool resend = false,
}) async {
  try {
    return await api.createActivity(
      category: category,
      type: type,
      quantity: quantity,
      date: date,
      resend: resend,
    );
  } on ApiException catch (e) {
    if (OfflineQueue.isNetworkError(e)) {
      await OfflineQueue.add({
        'category': category,
        'type': type,
        'quantity': quantity,
        'date': date,
      }, owner: api.userId);
      return null;
    }
    rethrow;
  }
}
