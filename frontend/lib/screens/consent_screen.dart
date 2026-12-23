import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/auth_provider.dart';
import '../theme/app_theme.dart';
import '../widgets/eco_widgets.dart';
import 'legal_screen.dart';

/// Blocking gate shown when the signed-in user has not accepted the current
/// Terms/Privacy version. Product endpoints return 403 until this succeeds.
class ConsentScreen extends StatefulWidget {
  const ConsentScreen({super.key});

  @override
  State<ConsentScreen> createState() => _ConsentScreenState();
}

class _ConsentScreenState extends State<ConsentScreen> {
  bool _accepted = false;
  bool _saving = false;
  String? _error;

  Future<void> _submit() async {
    if (!_accepted) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    final error = await context.read<AuthProvider>().acceptConsent();
    if (!mounted) return;
    setState(() {
      _saving = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final auth = context.watch<AuthProvider>();
    final theme = Theme.of(context);
    final version = auth.policyVersion ?? 'current';

    return Scaffold(
      appBar: AppBar(
        title: const Text('Review and accept'),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => auth.logout(),
            child: const Text('Log out'),
          ),
        ],
      ),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Icon(
                  Icons.verified_user_outlined,
                  size: 44,
                  color: context.eco.primary,
                ),
                const SizedBox(height: 14),
                Text(
                  'One quick step before you continue',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'We updated our Terms and Privacy Policy (version $version). '
                  'Please review them and accept to keep using EcoTrack. '
                  'Your consent is recorded with a timestamp.',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: context.muted,
                  ),
                ),
                const SizedBox(height: 20),
                EcoCard(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          Icons.description_outlined,
                          color: context.eco.primary,
                        ),
                        title: const Text('Terms and Conditions'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => openTerms(context),
                      ),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          Icons.privacy_tip_outlined,
                          color: context.eco.primary,
                        ),
                        title: const Text('Privacy Policy'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => openPrivacy(context),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                CheckboxListTile(
                  value: _accepted,
                  onChanged: _saving
                      ? null
                      : (value) => setState(() => _accepted = value == true),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(
                    'I have read and accept the current Terms and Privacy Policy.',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
                if (_error != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    _error!,
                    style: TextStyle(color: context.eco.danger),
                  ),
                ],
                const SizedBox(height: 12),
                FilledButton(
                  onPressed: (!_accepted || _saving) ? null : _submit,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    child: _saving
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('Accept and continue'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
