import 'package:flutter/foundation.dart';

/// A [ChangeNotifier] that ignores updates after it has been disposed.
///
/// Requests finish in the background, possibly after the user has logged out
/// and the provider is gone. Notifying then would throw.
abstract class SafeNotifier extends ChangeNotifier {
  bool _disposed = false;

  bool get isDisposed => _disposed;

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
