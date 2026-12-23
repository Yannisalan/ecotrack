import 'dart:async';

/// Reloads everything the server computes from activities.
///
/// Several changes in quick succession share the work: while one refresh runs,
/// any number of further calls lead to a single extra refresh afterwards, so
/// the result always includes the latest change.
class DerivedDataRefresher {
  DerivedDataRefresher(this._loads);

  final List<Future<void> Function()> _loads;

  Future<void>? _running;
  bool _again = false;

  Future<void> refresh() {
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
      await Future.wait([for (final load in _loads) load()]);
    } while (_again);
  }
}
