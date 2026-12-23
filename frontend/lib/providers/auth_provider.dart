import 'dart:async';

import 'package:flutter/foundation.dart';
import '../services/api_service.dart';
import '../services/error_messages.dart';

enum AuthStatus { unknown, authenticated, unauthenticated }

class AuthProvider extends ChangeNotifier {
  final ApiService api;
  AuthStatus status = AuthStatus.unknown;
  Map<String, dynamic>? user;

  /// Whether the signed-in user has accepted the current policy version.
  /// Defaults to true so an older backend that omits the field does not block
  /// the app; the current backend always sends it and can flip this to false.
  bool consentAccepted = true;
  String? policyVersion;

  /// Set when startup restoration fails for a transient (non-auth) reason, so
  /// the UI can offer a retry instead of kicking the user back to login.
  String? restoreError;

  int _timezoneRequest = 0;

  AuthProvider(this.api) {
    api.onUnauthorized = _handleExpired;
    api.onConsentRequired = _handleConsentRequired;
  }

  String get userName => (user?['name'] as String?) ?? '';
  String? get timezoneName => user?['timezone'] as String?;

  /// Runs once at startup. Keeps the session on a network error (never logs the
  /// user out just because the server was briefly unreachable).
  Future<void> restoreSession() async {
    await api.loadSession();

    // When the refresh token is an HttpOnly cookie we cannot inspect it, so we
    // always probe. Otherwise skip the round trip if nothing is stored.
    if (!api.refreshIsCookieBased && !api.hasSession) {
      status = AuthStatus.unauthenticated;
      restoreError = null;
      notifyListeners();
      return;
    }

    status = AuthStatus.unknown;
    restoreError = null;
    notifyListeners();

    try {
      // me() transparently refreshes an expired access token. A 401 that
      // reaches us here means the refresh token was rejected too.
      user = await api.me();
      _syncConsent();
      status = AuthStatus.authenticated;
      restoreError = null;
    } on ApiException catch (e) {
      if (e.isUnauthorized) {
        await api.clearSession();
        user = null;
        status = AuthStatus.unauthenticated;
        restoreError = null;
      } else {
        // Transient: keep the stored session and let the user retry.
        status = AuthStatus.unknown;
        restoreError = friendlyError(e);
      }
    }
    notifyListeners();
  }

  Future<void> retryRestore() => restoreSession();

  /// Returns null on success, or an error message to show.
  Future<String?> login(String email, String password) async {
    try {
      user = await api.login(email, password);
      _syncConsent();
      status = AuthStatus.authenticated;
      restoreError = null;
      notifyListeners();
      return null;
    } on ApiException catch (e) {
      // Wrong credentials get a specific, expected message.
      if (e.statusCode == 401) return ErrorMessages.loginFailed;
      return friendlyError(e);
    }
  }

  Future<String?> register(
    String name,
    String email,
    String password, {
    bool termsAccepted = false,
  }) async {
    try {
      user = await api.register(
        name,
        email,
        password,
        termsAccepted: termsAccepted,
      );
      _syncConsent();
      status = AuthStatus.authenticated;
      restoreError = null;
      notifyListeners();
      return null;
    } on ApiException catch (e) {
      return friendlyError(e);
    }
  }

  Future<void> logout() async {
    await api.logout();
    user = null;
    consentAccepted = true;
    policyVersion = null;
    status = AuthStatus.unauthenticated;
    restoreError = null;
    notifyListeners();
  }

  /// Returns null on success, or an error message to show. The current
  /// password is required by the backend so a stolen access token alone cannot
  /// destroy the account.
  Future<String?> deleteAccount(String password) async {
    try {
      await api.deleteAccount(password);
    } on ApiException catch (e) {
      return friendlyError(e);
    }
    await logout();
    return null;
  }

  /// Records affirmative consent for the current policy version.
  Future<String?> acceptConsent() async {
    final version = policyVersion ?? api.lastPolicyVersion;
    if (version == null || version.isEmpty) {
      return 'Please reload the app and try again.';
    }
    try {
      await api.acceptConsent(version);
    } on ApiException catch (e) {
      return friendlyError(e);
    }
    consentAccepted = true;
    policyVersion = api.lastPolicyVersion ?? version;
    if (user != null) {
      user = {
        ...user!,
        'terms_accepted': true,
        'policy_version': policyVersion,
      };
    }
    notifyListeners();
    return null;
  }

  /// Shows the new timezone immediately. Returns null once it is saved, or an
  /// error message after the previous one has been restored.
  Future<String?> updateTimezone(String timezoneName) async {
    final previous = this.timezoneName;
    final request = ++_timezoneRequest;
    // Only the timezone is touched, and never for a user who has logged out.
    void show(Object? value) {
      if (user == null || request != _timezoneRequest) return;
      user = {...user!, 'timezone': value};
      notifyListeners();
    }

    show(timezoneName);
    try {
      final saved = await api.updateTimezone(timezoneName);
      show(saved['timezone'] ?? timezoneName);
      return null;
    } on ApiException catch (e) {
      show(previous);
      return friendlyError(e);
    }
  }

  /// Requests a reset token. Returns (error, token): error is non-null on
  /// failure; token is the raw reset token when the backend echoes it (debug
  /// builds without email delivery).
  Future<(String?, String?)> forgotPassword(String email) async {
    try {
      final token = await api.forgotPassword(email);
      return (null, token);
    } on ApiException catch (e) {
      return (friendlyError(e), null);
    }
  }

  /// Returns null on success, or an error message to show.
  Future<String?> resetPassword(String token, String password) async {
    try {
      await api.resetPassword(token, password);
      return null;
    } on ApiException catch (e) {
      return friendlyError(e);
    }
  }

  /// Returns null on success, or an error message to show. On success the
  /// session is dropped because the server invalidated all existing tokens.
  Future<String?> changePassword(
    String currentPassword,
    String newPassword,
  ) async {
    try {
      await api.changePassword(currentPassword, newPassword);
    } on ApiException catch (e) {
      return friendlyError(e);
    }
    await logout();
    return null;
  }

  void _syncConsent() {
    consentAccepted = api.lastConsentAccepted ?? consentAccepted;
    policyVersion = api.lastPolicyVersion ?? policyVersion;
  }

  /// A policy change can land mid-session; show the gate instead of leaving
  /// the user with a screen full of 403s.
  void _handleConsentRequired() {
    if (!consentAccepted) return;
    consentAccepted = false;
    notifyListeners();
  }

  /// The session is definitively gone (refresh rejected). Drop local state only;
  /// there is nothing useful to tell the server.
  void _handleExpired() {
    if (status == AuthStatus.unauthenticated) return;
    user = null;
    consentAccepted = true;
    policyVersion = null;
    status = AuthStatus.unauthenticated;
    unawaited(api.clearSession());
    notifyListeners();
  }
}
