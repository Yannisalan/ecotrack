import 'dart:async';

/// Something the server computes and a provider keeps a copy of.
class RefreshSource {
  RefreshSource(this._load, {required this.failed});

  final Future<void> Function() _load;

  /// Whether the last load failed, so what is shown may be out of date.
  final bool Function() failed;

  Future<void>? _running;
  bool _again = false;

  /// Loads once more after a load that is already running, which may have
  /// started before the latest change. Any number of calls share that one.
  Future<void> _refresh() {
    final running = _running;
    if (running != null) {
      _again = true;
      return running;
    }
    return _running = _run().whenComplete(() => _running = null);
  }

  Future<void> _run() async {
    do {
      _again = false;
      await _load();
    } while (_again);
  }
}

/// Keeps everything the server computes from activities and goals up to date.
///
/// Sources are independent, so a slow one does not hold back the others. One
/// that fails is retried a few times on its own, and again by [ensureFresh].
class DerivedDataRefresher {
  DerivedDataRefresher(
    this._sources, {
    this.maxAge = const Duration(minutes: 5),
    this.retryDelays = const [Duration(seconds: 2), Duration(seconds: 6)],
    DateTime Function() now = DateTime.now,
  }) : _now = now,
       _refreshedAt = now();

  final List<RefreshSource> _sources;

  /// How long data is trusted before [ensureFresh] reloads it.
  final Duration maxAge;
  final List<Duration> retryDelays;
  final DateTime Function() _now;

  DateTime _refreshedAt;
  Timer? _retry;
  int _attempts = 0;
  bool _disposed = false;

  /// Reloads [only] these sources, or all of them.
  Future<void> refresh([List<RefreshSource>? only]) {
    if (only == null) _refreshedAt = _now();
    _attempts = 0;
    return _load(only ?? _sources);
  }

  /// Reloads what is out of date: everything after [maxAge], otherwise only
  /// what failed to load. Does nothing when all is well.
  Future<void> ensureFresh() async {
    if (_now().difference(_refreshedAt) >= maxAge) return refresh();
    final failed = _failed;
    if (failed.isNotEmpty) await refresh(failed);
  }

  /// Tries failed sources again shortly, a limited number of times.
  void retryFailed() {
    if (_disposed || (_retry?.isActive ?? false)) return;
    if (_attempts >= retryDelays.length || _failed.isEmpty) return;
    _retry = Timer(retryDelays[_attempts++], () => _load(_failed));
  }

  void dispose() {
    _disposed = true;
    _retry?.cancel();
  }

  List<RefreshSource> get _failed => [
    for (final source in _sources)
      if (source.failed()) source,
  ];

  Future<void> _load(List<RefreshSource> sources) async {
    if (_disposed) return;
    await Future.wait([for (final source in sources) source._refresh()]);
    retryFailed();
  }
}
