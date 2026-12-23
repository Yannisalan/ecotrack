
import '../services/api_service.dart';
import '../services/error_messages.dart';
import '../services/stats_api.dart';
import 'safe_notifier.dart';

String monthKey(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}';

class CalendarProvider extends SafeNotifier {
  final ApiService api;
  CalendarProvider(this.api, {DateTime? initialMonth})
    : month = initialMonth ?? DateTime(DateTime.now().year, DateTime.now().month);

  DateTime month;
  List<Map<String, dynamic>> days = [];
  final Map<String, List<Map<String, dynamic>>> _byMonth = {};
  bool loading = false;
  String? error;

  String get monthKeyValue => monthKey(month);
  String get monthLabel => '${_monthNames[month.month - 1]} ${month.year}';

  int _requestId = 0;

  Future<void> load() async {
    final id = ++_requestId;
    loading = true;
    error = null;
    notifyListeners();
    try {
      final key = monthKeyValue;
      final data = await api.getCalendar(key);
      if (id != _requestId) return; // the user moved to another month
      days = _byMonth[key] = (data['days'] as List? ?? const [])
          .cast<Map<String, dynamic>>();
    } on ApiException catch (e) {
      if (id != _requestId) return;
      error = friendlyError(e);
    }
    loading = false;
    notifyListeners();
  }

  Future<void> previousMonth() async {
    await _show(DateTime(month.year, month.month - 1));
  }

  Future<void> nextMonth() async {
    await _show(DateTime(month.year, month.month + 1));
  }

  /// Shows a month seen before at once and reloads it in the background. A new
  /// month starts empty rather than showing the previous month's days.
  Future<void> _show(DateTime value) {
    month = value;
    days = _byMonth[monthKeyValue] ?? [];
    return load();
  }
}

const _monthNames = [
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];
