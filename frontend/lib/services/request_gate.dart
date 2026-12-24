import 'dart:async';
import 'dart:collection';

/// Lets a save overtake the background reads around it.
///
/// A small server answers one request at a time, so a dozen reads sent at once
/// make everything after them wait. Only a few reads are therefore on their
/// way at any moment, and none is started while a write is. Writes never wait.
class RequestGate {
  static const maxReads = 2;

  int _reads = 0;
  int _writes = 0;
  final _waiting = Queue<Completer<void>>();

  Future<T> read<T>(Future<T> Function() send) async {
    if (_waiting.isNotEmpty || !_open) {
      final turn = Completer<void>();
      _waiting.add(turn);
      await turn.future; // counted by _next
    } else {
      _reads++;
    }
    try {
      return await send();
    } finally {
      _reads--;
      _next();
    }
  }

  Future<T> write<T>(Future<T> Function() send) async {
    _writes++;
    try {
      return await send();
    } finally {
      _writes--;
      _next();
    }
  }

  bool get _open => _writes == 0 && _reads < maxReads;

  void _next() {
    while (_waiting.isNotEmpty && _open) {
      _reads++;
      _waiting.removeFirst().complete();
    }
  }
}
