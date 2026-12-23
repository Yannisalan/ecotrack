typedef Item = Map<String, dynamic>;
typedef ListEdit = List<Item> Function(List<Item> items);

/// A list that shows changes before the server has confirmed them.
///
/// The last state confirmed by the server ([_confirmed]) and the changes still
/// in flight ([_pending]) are kept apart, and [items] is the first with the
/// second applied on top. Rolling a change back therefore only means dropping
/// it: other changes, and any reload that arrived meanwhile, are unaffected.
class OptimisticList {
  OptimisticList(this._onChange);

  final void Function() _onChange;

  List<Item> _confirmed = const [];
  final List<ListEdit> _pending = [];
  final Map<Object, Future<void>> _queues = {};
  int _revision = 0;
  int _nextTemporaryId = -1;

  List<Item> _items = const [];

  /// What the UI should show. Treat as read-only.
  List<Item> get items => _items;

  /// Changes whenever a mutation is confirmed. A load that began under an
  /// older revision may predate that mutation and must not be applied.
  int get revision => _revision;

  /// An id for a record the server has not created yet. Always negative.
  int temporaryId() => _nextTemporaryId--;

  static bool isTemporary(Item item) => ((item['id'] as num?) ?? 0) < 0;

  /// Applies a loaded list. Returns false, changing nothing, when a mutation
  /// was confirmed after the load began.
  bool replace(List<Item> loaded, {required int ifRevision}) {
    if (ifRevision != _revision) return false;
    _confirmed = loaded;
    _refresh();
    return true;
  }

  void append(List<Item> more) {
    final known = {for (final item in _confirmed) item['id']};
    _confirmed = [
      ..._confirmed,
      ...more.where((item) => !known.contains(item['id'])),
    ];
    _refresh();
  }

  /// Shows [preview] at once and runs [request].
  ///
  /// On success [confirm] turns the confirmed list into its new state. On
  /// failure the preview disappears and the error is rethrown. Requests that
  /// share a [key] run one after another, so two edits of the same record
  /// reach the server in the order they were made.
  Future<T> mutate<T>({
    required ListEdit preview,
    required Future<T> Function() request,
    required List<Item> Function(List<Item> confirmed, T result) confirm,
    Object? key,
  }) async {
    // A fresh closure, so removing it never removes another change.
    List<Item> edit(List<Item> items) => preview(items);
    _pending.add(edit);
    _refresh();
    try {
      final result = await _inOrder(key, request);
      _confirmed = confirm(_confirmed, result);
      _revision++;
      return result;
    } finally {
      _pending.remove(edit);
      _refresh();
    }
  }

  Future<T> _inOrder<T>(Object? key, Future<T> Function() request) async {
    if (key == null) return request();
    final previous = _queues[key];
    final result = previous == null
        ? request()
        : previous.then((_) => request());
    // The queue only tracks completion; callers handle the error themselves.
    final done = result.then<void>((_) {}, onError: (_) {});
    _queues[key] = done;
    try {
      return await result;
    } finally {
      if (identical(_queues[key], done)) _queues.remove(key);
    }
  }

  void _refresh() {
    _items = _pending.fold(_confirmed, (items, edit) => edit(items));
    _onChange();
  }
}

/// Common edits. Each returns a new list and leaves the original untouched.
List<Item> withoutId(List<Item> items, int id) =>
    items.where((item) => item['id'] != id).toList();

List<Item> patchId(List<Item> items, int id, Item patch) => [
  for (final item in items)
    if (item['id'] == id) {...item, ...patch} else item,
];
