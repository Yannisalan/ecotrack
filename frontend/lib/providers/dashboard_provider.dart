import '../services/api_service.dart';
import '../services/error_messages.dart';
import '../services/stats_api.dart';
import 'history_provider.dart' show ActivityChange;
import 'safe_notifier.dart';

class DashboardProvider extends SafeNotifier {
  final ApiService api;
  DashboardProvider(this.api);

  String period = 'week'; // 'week' = last 7 days, 'month' = last 30 days
  bool loading = false;
  String? error;

  /// Totals as last known from the server, and changes it has not confirmed.
  Map<String, dynamic>? _confirmed;
  final _pending = <Object, ActivityChange>{};

  /// The totals to show: the confirmed ones with the pending changes on top.
  Map<String, dynamic>? summary;
  Map<String, dynamic>? score; // null when there is no data in the period
  Map<String, dynamic>? scoreExplanation;
  Map<String, dynamic>? comparison; // current vs previous equal-length window
  List<Map<String, dynamic>> recommendations = [];

  int _requestId = 0;

  /// Counts the changes applied here, to recognise older responses.
  int _revision = 0;

  /// Last response per period, so switching back is instant while it reloads.
  final Map<String, Map<String, dynamic>> _byPeriod = {};

  /// Set when the backend predates the combined endpoint.
  bool _combinedUnavailable = false;

  /// Reloads the current period. Called after data changes and on pull to
  /// refresh, so what is remembered for the other period is dropped.
  Future<void> load() {
    _byPeriod.removeWhere((key, _) => key != period);
    return _load();
  }

  Future<void> _load() async {
    final id = ++_requestId;
    final requested = period;
    final revision = _revision;
    loading = true;
    error = null;
    notifyListeners();
    try {
      final data = await _fetch(requested);
      if (id != _requestId) return; // a newer request replaced this one
      // Read before the latest change; the refresh that follows every change
      // brings the current numbers.
      if (revision == _revision) {
        _byPeriod[requested] = data;
        _show(data);
      }
    } on ApiException catch (e) {
      if (id != _requestId) return;
      error = friendlyError(e);
    }
    loading = false;
    notifyListeners();
  }

  /// Moves the totals by one saved change at once, without waiting for the
  /// server to add everything up again. A refresh must follow: it brings what
  /// is not worked out here, such as the score.
  void applyChange(ActivityChange change) {
    _revision++;
    _byPeriod.clear();
    _confirmed = _apply(_confirmed, change);
    _addUp();
    notifyListeners();
  }

  /// Shows [change] while it is being saved. Call the result when the outcome
  /// is known: it takes only this change back.
  void Function() addPending(ActivityChange change) {
    final key = Object(); // two changes may be equal
    _pending[key] = change;
    _addUp();
    notifyListeners();
    return () {
      _pending.remove(key);
      _addUp();
      notifyListeners();
    };
  }

  void _addUp() => summary = _pending.values.fold(_confirmed, _apply);

  static Map<String, dynamic>? _apply(
    Map<String, dynamic>? summary,
    ActivityChange change,
  ) => summary == null
      ? null
      : _shift(_shift(summary, change.before, -1), change.after, 1);

  /// [summary] with [activity] added (sign 1) or taken out (sign -1).
  static Map<String, dynamic> _shift(
    Map<String, dynamic> summary,
    Map<String, dynamic>? activity,
    int sign,
  ) {
    final daily = (summary['daily'] as List? ?? const [])
        .cast<Map<String, dynamic>>();
    final kg = (activity?['co2_kg'] as num?)?.toDouble();
    if (kg == null || !daily.any((day) => day['date'] == activity!['date'])) {
      return summary; // outside the period shown
    }
    double moved(Object? value, num by) {
      final result = ((value as num?) ?? 0) + sign * by;
      return result <= 0 ? 0 : double.parse(result.toStringAsFixed(3));
    }

    final categories = summary['by_category'] as Map<String, dynamic>? ?? {};
    final name = activity!['category'] as String;
    final category = categories[name] as Map<String, dynamic>? ?? {};
    return {
      ...summary,
      'total_co2_kg': moved(summary['total_co2_kg'], kg),
      'by_category': {
        ...categories,
        name: {
          ...category,
          'co2_kg': moved(category['co2_kg'], kg),
          'quantity': moved(
            category['quantity'],
            activity['quantity'] as num? ?? 0,
          ),
          'entries': moved(category['entries'], 1).toInt(),
        },
      },
      'daily': [
        for (final day in daily)
          day['date'] == activity['date']
              ? {...day, 'co2_kg': moved(day['co2_kg'], kg)}
              : day,
      ],
    };
  }

  Future<Map<String, dynamic>> _fetch(String period) async {
    if (!_combinedUnavailable) {
      try {
        return await api.getDashboard(period);
      } on ApiException catch (e) {
        if (e.statusCode != 404) rethrow;
        // The app and the API deploy separately; use the older endpoints.
        _combinedUnavailable = true;
      }
    }
    final results = await Future.wait<Object?>(<Future<Object?>>[
      api.getSummary(period),
      api.getScore(period),
      api.getRecommendations(period),
      api.getCompare(period),
    ]);
    return {
      'summary': results[0],
      'score': results[1],
      'recommendations': {'recommendations': results[2]},
      'compare': results[3],
    };
  }

  void _show(Map<String, dynamic> data) {
    _confirmed = data['summary'] as Map<String, dynamic>?;
    _addUp();
    final scoreData = data['score'] as Map<String, dynamic>?;
    score = scoreData?['eco_score'] as Map<String, dynamic>?;
    scoreExplanation = scoreData?['explanation'] as Map<String, dynamic>?;
    final recs = data['recommendations'] as Map<String, dynamic>?;
    recommendations = (recs?['recommendations'] as List? ?? const [])
        .cast<Map<String, dynamic>>();
    comparison = data['compare'] as Map<String, dynamic>?;
  }

  Future<void> setPeriod(String value) async {
    if (value == period) return;
    period = value;
    final remembered = _byPeriod[value];
    if (remembered != null) _show(remembered);
    await _load();
  }
}
