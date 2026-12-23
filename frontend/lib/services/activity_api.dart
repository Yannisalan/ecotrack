import 'api_service.dart';

typedef ActivityOptions = Map<String, Map<String, dynamic>>;

/// The activity types are public, the same for every user, and only change with
/// a backend release, so one copy per client is kept for a while.
final _optionsCache = Expando<({ActivityOptions options, DateTime expires})>();
const _maxPage = 200;
const _optionsLifetime = Duration(hours: 1);

extension ActivityApi on ApiService {
  /// category -> {unit: 'km', types: [...]}
  Future<ActivityOptions> getActivityOptions() async {
    final cached = _optionsCache[this];
    if (cached != null && DateTime.now().isBefore(cached.expires)) {
      return cached.options;
    }
    final data = await request('GET', '/api/activities/options', auth: false);
    final cats = data['categories'] as Map<String, dynamic>;
    final options = cats.map(
      (k, v) => MapEntry(k, v as Map<String, dynamic>),
    );
    _optionsCache[this] = (
      options: options,
      expires: DateTime.now().add(_optionsLifetime),
    );
    return options;
  }

  /// Every activity, newest first. The server returns at most [_maxPage] rows
  /// per request, so this reads page after page.
  Future<List<Map<String, dynamic>>> listAllActivities() async {
    final byId = <Object?, Map<String, dynamic>>{};
    var offset = 0;
    while (true) {
      final data = await listActivities(limit: _maxPage, offset: offset);
      final page = (data['activities'] as List).cast<Map<String, dynamic>>();
      for (final activity in page) {
        byId[activity['id']] = activity;
      }
      offset += page.length;
      if (page.isEmpty || offset >= (data['total'] as num)) {
        return byId.values.toList();
      }
    }
  }

  /// Sends several activities in one request. Entries the server already has
  /// are recognised and not counted twice.
  Future<List<Map<String, dynamic>>> createActivities(
    List<Map<String, dynamic>> activities,
  ) async {
    final data = await request(
      'POST',
      '/api/activities/batch',
      body: {'activities': activities, 'resend': true},
    );
    return (data['results'] as List? ?? const []).cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> createActivity({
    required String category,
    required String type,
    required double quantity,
    required String date,
    bool resend = false,
  }) async {
    final data = await request(
      'POST',
      '/api/activities',
      body: {
        'category': category,
        'type': type,
        'quantity': quantity,
        'date': date,
        if (resend) 'resend': true,
      },
    );
    return data['activity'] as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> updateActivity(
    int id, {
    required String category,
    required String type,
    required double quantity,
    required String date,
  }) async {
    final data = await request(
      'PATCH',
      '/api/activities/$id',
      body: {
        'category': category,
        'type': type,
        'quantity': quantity,
        'date': date,
      },
    );
    return data['activity'] as Map<String, dynamic>;
  }

  Future<void> deleteActivity(int id) async {
    await request('DELETE', '/api/activities/$id');
  }

  /// Returns {activities: [...], total, limit, offset}
  Future<Map<String, dynamic>> listActivities({
    String? category,
    int limit = 20,
    int offset = 0,
  }) {
    final query = <String, String>{'limit': '$limit', 'offset': '$offset'};
    if (category != null && category.isNotEmpty) {
      query['category'] = category;
    }
    return request(
      'GET',
      '/api/activities',
      query: query,
    );
  }
}
