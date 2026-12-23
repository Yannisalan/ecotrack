import '../services/achievements_api.dart';
import '../services/api_service.dart';
import '../services/error_messages.dart';
import 'safe_notifier.dart';

class AchievementsProvider extends SafeNotifier {
  final ApiService api;
  AchievementsProvider(this.api);

  List<Map<String, dynamic>> achievements = [];
  int currentStreak = 0;
  int longestStreak = 0;
  int activityCount = 0; // everything the user has ever logged
  bool loading = false;
  String? error;

  int get unlocked => achievements.where((a) => a['earned'] == true).length;
  int get total => achievements.length;

  List<Map<String, dynamic>> byCategory(String category) =>
      achievements.where((a) => a['category'] == category).toList();

  int _requestId = 0;

  Future<void> load() async {
    final id = ++_requestId;
    loading = true;
    error = null;
    notifyListeners();
    try {
      final data = await api.getAchievements();
      if (id != _requestId) return; // a newer load replaced this one
      achievements = (data['achievements'] as List)
          .cast<Map<String, dynamic>>();
      final streak = data['streak'] as Map<String, dynamic>?;
      currentStreak = (streak?['current'] as num?)?.toInt() ?? 0;
      longestStreak = (streak?['longest'] as num?)?.toInt() ?? 0;
      final metrics = data['metrics'] as Map<String, dynamic>?;
      activityCount = (metrics?['activities'] as num?)?.toInt() ?? 0;
    } on ApiException catch (e) {
      if (id != _requestId) return;
      error = friendlyError(e);
    }
    loading = false;
    notifyListeners();
  }
}
