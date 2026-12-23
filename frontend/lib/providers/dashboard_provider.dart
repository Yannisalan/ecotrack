import '../services/api_service.dart';
import '../services/error_messages.dart';
import '../services/stats_api.dart';
import 'safe_notifier.dart';

class DashboardProvider extends SafeNotifier {
  final ApiService api;
  DashboardProvider(this.api);

  String period = 'week'; // 'week' = last 7 days, 'month' = last 30 days
  bool loading = false;
  String? error;
  Map<String, dynamic>? summary;
  Map<String, dynamic>? score; // null when there is no data in the period
  Map<String, dynamic>? scoreExplanation;
  Map<String, dynamic>? comparison; // current vs previous equal-length window
  List<Map<String, dynamic>> recommendations = [];

  int _requestId = 0;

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
    loading = true;
    error = null;
    notifyListeners();
    try {
      final data = await _fetch(requested);
      if (id != _requestId) return; // a newer request replaced this one
      _byPeriod[requested] = data;
      _show(data);
    } on ApiException catch (e) {
      if (id != _requestId) return;
      error = friendlyError(e);
    }
    loading = false;
    notifyListeners();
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
    summary = data['summary'] as Map<String, dynamic>?;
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
