import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../providers/achievements_provider.dart';
import '../providers/auth_provider.dart';
import '../providers/dashboard_provider.dart';
import '../providers/settings_provider.dart';
import '../services/activity_api.dart';
import '../services/api_service.dart';
import '../services/error_messages.dart';
import '../services/reports_api.dart';
import '../theme/app_theme.dart';
import '../widgets/app_header.dart';
import '../widgets/eco_meta.dart';
import '../widgets/eco_widgets.dart';
import 'legal_screen.dart';
import 'tips_screen.dart';

class ProfileScreen extends StatefulWidget {
  const ProfileScreen({super.key});

  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends State<ProfileScreen> {
  double _commuteKm = 18;
  String _diet = 'low_meat';
  String _energy = 'heat_pump';
  bool _exporting = false;
  bool _reporting = false;
  bool _deleting = false;

  double get _annualBaselineKg =>
      _commuteKm * 250 * 0.16 +
      switch (_diet) { 'plant' => 1200.0, 'low_meat' => 1900.0, _ => 2800.0 } +
      switch (_energy) { 'solar' => 600.0, 'heat_pump' => 1400.0, _ => 2400.0 };

  String _themeModeLabel(ThemeMode mode) => switch (mode) {
    ThemeMode.system => 'System — follow your device setting',
    ThemeMode.light => 'Light — lab-clean mint',
    ThemeMode.dark => 'Dark — bioluminescent lab',
  };

  Future<void> _export({required bool asJson}) async {
    setState(() => _exporting = true);
    try {
      final activities = await context.read<ApiService>().listAllActivities();
      final text = asJson
          ? const JsonEncoder.withIndent('  ').convert(activities)
          : _toCsv(activities);
      await Clipboard.setData(ClipboardData(text: text));
      if (!mounted) return;
      ecoSnack(
        context,
        '${activities.length} activities copied to clipboard as ${asJson ? 'JSON' : 'CSV'}.',
      );
    } on ApiException catch (e) {
      if (mounted) ecoSnack(context, friendlyError(e), error: true);
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _fetchServerReport({required bool pdf}) async {
    setState(() => _reporting = true);
    final api = context.read<ApiService>();
    final period = context.read<DashboardProvider>().period;
    try {
      if (pdf) {
        final bytes = await api.getSummaryPdf(period);
        await Clipboard.setData(
          ClipboardData(text: base64Encode(bytes)),
        );
        if (!mounted) return;
        ecoSnack(
          context,
          'Summary PDF (${bytes.length} bytes) copied to clipboard as base64.',
        );
      } else {
        final csv = await api.getActivitiesCsv(period);
        await Clipboard.setData(ClipboardData(text: csv));
        if (!mounted) return;
        ecoSnack(context, 'Server CSV report ($period) copied to clipboard.');
      }
    } on ApiException catch (e) {
      if (mounted) ecoSnack(context, friendlyError(e), error: true);
    } finally {
      if (mounted) setState(() => _reporting = false);
    }
  }

  String _toCsv(List<Map<String, dynamic>> activities) {
    final buffer = StringBuffer('date,category,type,quantity,unit,co2_kg\n');
    for (final a in activities) {
      buffer.writeln(
        '${a['date']},${a['category']},${a['type']},${a['quantity']},${a['unit']},${a['co2_kg']}',
      );
    }
    return buffer.toString();
  }

  Future<void> _confirmDelete() async {
    // The backend requires the current password: a stolen access token alone
    // must not be able to destroy the account.
    final password = await showDialog<String>(
      context: context,
      builder: (_) => const _DeleteAccountDialog(),
    );
    if (password == null || !mounted) return;

    setState(() => _deleting = true);
    final error = await context.read<AuthProvider>().deleteAccount(password);
    if (!mounted) return;
    if (error != null) {
      setState(() => _deleting = false);
      ecoSnack(context, error, error: true);
    }
  }

  Future<void> _showTimezone() async {
    final auth = context.read<AuthProvider>();
    final selected = await showDialog<String>(
      context: context,
      builder: (_) => _TimezoneDialog(current: auth.timezoneName),
    );
    if (selected == null || !mounted) return;
    final error = await auth.updateTimezone(selected);
    if (!mounted) return;
    ecoSnack(
      context,
      error ?? 'Timezone set to $selected.',
      error: error != null,
    );
  }

  Future<void> _showChangePassword() async {
    final result = await showDialog<String?>(
      context: context,
      builder: (_) => const _ChangePasswordDialog(),
    );
    if (!mounted || result == null) return;
    ecoSnack(context, result);
  }

  @override
  Widget build(BuildContext context) {
    final auth = context.watch<AuthProvider>();
    final settings = context.watch<SettingsProvider>();
    final score = context.select<DashboardProvider, Map<String, dynamic>?>(
      (d) => d.score,
    );
    final (streak, activityCount) = context
        .select<AchievementsProvider, (int, int)>(
          (a) => (a.currentStreak, a.activityCount),
        );
    final theme = Theme.of(context);
    final name = auth.userName.isNotEmpty ? auth.userName : 'User';
    final grade = score?['grade'] as String?;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 130),
      children: [
        // Identity
        EcoCard(
          padding: const EdgeInsets.all(18),
          child: Row(
            children: [
              CircleAvatar(
                radius: 30,
                backgroundColor: context.eco.primary.withValues(alpha: 0.15),
                child: Text(
                  name.isNotEmpty ? name[0].toUpperCase() : 'U',
                  style: theme.textTheme.headlineSmall?.copyWith(
                    color: context.eco.primary,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      auth.user?['email']?.toString() ?? '',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: context.muted,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        if (grade != null)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 9,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: ecoGradeColor(
                                context,
                                grade,
                              ).withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              grade,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: ecoGradeColor(context, grade),
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        const SizedBox(width: 8),
                        Icon(
                          Icons.local_fire_department,
                          size: 15,
                          color: context.eco.warning,
                        ),
                        Text(
                          ' $streak day streak · $activityCount logged',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: context.muted,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),

        // Baseline estimator
        EcoCard(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.calculate_outlined,
                    size: 18,
                    color: context.eco.primary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Baseline Footprint Estimator',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                'Local estimate from your lifestyle inputs — not saved to your account.',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: context.muted,
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Daily commute',
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                  Text(
                    '${_commuteKm.round()} km/day',
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              Slider(
                value: _commuteKm,
                min: 0,
                max: 60,
                divisions: 60,
                label: '${_commuteKm.round()} km',
                onChanged: (v) => setState(() => _commuteKm = v),
              ),
              const SizedBox(height: 6),
              Text('Diet profile', style: theme.textTheme.bodySmall),
              const SizedBox(height: 6),
              _choiceRow(
                [
                  ('plant', 'Plant-rich'),
                  ('low_meat', 'Flexitarian'),
                  ('standard', 'Omnivore'),
                ],
                _diet,
                (v) => setState(() => _diet = v),
              ),
              const SizedBox(height: 14),
              Text('Home energy', style: theme.textTheme.bodySmall),
              const SizedBox(height: 6),
              _choiceRow(
                [
                  ('solar', 'Solar rooftop'),
                  ('heat_pump', 'Heat pump'),
                  ('gas', 'Gas / grid'),
                ],
                _energy,
                (v) => setState(() => _energy = v),
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: context.eco.primary.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'ESTIMATED BASELINE',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: context.eco.primary,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 0.6,
                            ),
                          ),
                          Text(
                            '${(_annualBaselineKg / 1000).toStringAsFixed(2)} t CO₂ / year',
                            style: theme.textTheme.titleMedium?.copyWith(
                              color: context.eco.primary,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Text(
                      'EU avg: 8.5 t',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: context.muted,
                        fontSize: 10,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),

        // Preferences
        EcoCard(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionLabel(
                label: 'Preferences',
                icon: Icons.settings_outlined,
              ),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Measurement units',
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          settings.unitsLabel(),
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: context.muted,
                            fontSize: 10.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: PillSegmented<UnitSystem>(
                  options: const [UnitSystem.metric, UnitSystem.imperial],
                  value: settings.units,
                  onChanged: settings.setUnits,
                  labelOf: (u) => u == UnitSystem.metric
                      ? 'Metric (km, L)'
                      : 'Imperial (mi, gal)',
                ),
              ),
              const SizedBox(height: 18),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  Icons.palette_outlined,
                  color: context.eco.primary,
                ),
                title: Text(
                  'Color theme',
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                subtitle: Text(
                  _themeModeLabel(settings.themeMode),
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: context.muted,
                    fontSize: 10.5,
                  ),
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => showThemeModeSheet(context, settings),
              ),
              const Divider(height: 18),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  Icons.public_outlined,
                  color: context.eco.primary,
                ),
                title: Text(
                  'Timezone',
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                subtitle: Text(
                  auth.timezoneName ?? 'Server local time (not set)',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: context.muted,
                    fontSize: 10.5,
                  ),
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: _showTimezone,
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),

        // Data export
        EcoCard(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionLabel(
                label: 'Data Export',
                icon: Icons.download_outlined,
              ),
              Text(
                'Copies all your logged activities to the clipboard.',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: context.muted,
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _exporting ? null : () => _export(asJson: false),
                      icon: const Icon(Icons.table_chart_outlined, size: 17),
                      label: const Text('Export CSV'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _exporting ? null : () => _export(asJson: true),
                      icon: const Icon(Icons.data_object, size: 17),
                      label: const Text('Export JSON'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),

        // Server-generated reports
        EcoCard(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionLabel(
                label: 'Server Reports',
                icon: Icons.description_outlined,
              ),
              Text(
                'Generated by the backend for the selected period '
                '(week/month). Copies to the clipboard.',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: context.muted,
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _reporting
                          ? null
                          : () => _fetchServerReport(pdf: false),
                      icon: const Icon(Icons.grid_on_outlined, size: 17),
                      label: const Text('CSV report'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _reporting
                          ? null
                          : () => _fetchServerReport(pdf: true),
                      icon: const Icon(Icons.picture_as_pdf_outlined, size: 17),
                      label: const Text('PDF summary'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),

        // Tools
        EcoCard(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionLabel(
                label: 'Tips',
                icon: Icons.lightbulb_outlined,
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: TintedIcon(
                  icon: Icons.lightbulb_outlined,
                  color: context.eco.categoryWater,
                ),
                title: const Text('Tips'),
                subtitle: const Text('Practical ways to reduce your footprint'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const TipsScreen()),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),

        // Account
        EcoCard(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionLabel(
                label: 'Account',
                icon: Icons.shield_outlined,
              ),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: () => context.read<AuthProvider>().logout(),
                  icon: const Icon(Icons.logout, size: 17),
                  label: const Text('Log out'),
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: _showChangePassword,
                  icon: const Icon(Icons.lock_reset_outlined, size: 17),
                  label: const Text('Change password'),
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: context.eco.danger,
                    side: BorderSide(color: context.eco.danger),
                  ),
                  onPressed: _deleting ? null : _confirmDelete,
                  icon: _deleting
                      ? SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: context.eco.danger,
                          ),
                        )
                      : const Icon(Icons.delete_forever_outlined, size: 17),
                  label: const Text('Delete account'),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),

        // Legal
        EcoCard(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionLabel(
                label: 'Legal',
                icon: Icons.gavel_outlined,
              ),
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
      ],
    );
  }

  Widget _choiceRow(
    List<(String, String)> options,
    String selected,
    ValueChanged<String> onChanged,
  ) {
    return Row(
      children: [
        for (var i = 0; i < options.length; i++) ...[
          if (i > 0) const SizedBox(width: 8),
          Expanded(
            child: GestureDetector(
              onTap: () => onChanged(options[i].$1),
              child: Container(
                padding: const EdgeInsets.symmetric(vertical: 9),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: selected == options[i].$1
                      ? context.eco.primary
                      : context.eco.surfaceElevated,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  options[i].$2,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: selected == options[i].$1
                        ? Theme.of(context).colorScheme.onPrimary
                        : null,
                    fontWeight: FontWeight.w600,
                    fontSize: 10.5,
                  ),
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// Prompts for the current and new password. Pops with a success message on
/// completion, or null if the user cancelled. All sessions are invalidated by
/// the backend after a change, so AuthProvider logs the user out on success.
class _ChangePasswordDialog extends StatefulWidget {
  const _ChangePasswordDialog();

  @override
  State<_ChangePasswordDialog> createState() => _ChangePasswordDialogState();
}

class _ChangePasswordDialogState extends State<_ChangePasswordDialog> {
  final _formKey = GlobalKey<FormState>();
  final _current = TextEditingController();
  final _next = TextEditingController();
  bool _saving = false;
  bool _obscure = true;
  String? _error;

  @override
  void dispose() {
    _current.dispose();
    _next.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    final error = await context.read<AuthProvider>().changePassword(
      _current.text,
      _next.text,
    );
    if (!mounted) return;
    if (error != null) {
      setState(() {
        _saving = false;
        _error = error;
      });
      return;
    }
    Navigator.of(context).pop('Password changed. Please log in again.');
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('Change password'),
      content: Form(
        key: _formKey,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextFormField(
              controller: _current,
              obscureText: _obscure,
              autofillHints: const [AutofillHints.password],
              decoration: const InputDecoration(
                labelText: 'Current password',
                border: OutlineInputBorder(),
              ),
              validator: (v) =>
                  (v == null || v.isEmpty) ? 'Enter your current password' : null,
            ),
            const SizedBox(height: 14),
            TextFormField(
              controller: _next,
              obscureText: _obscure,
              autofillHints: const [AutofillHints.newPassword],
              onFieldSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                labelText: 'New password',
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  icon: Icon(
                    _obscure
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                  ),
                  onPressed: () => setState(() => _obscure = !_obscure),
                ),
              ),
              validator: (v) {
                if (v == null || v.isEmpty) return 'Enter a new password';
                if (v.length < 8) return 'Use a longer password';
                return null;
              },
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(_error!, style: TextStyle(color: scheme.error)),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _saving ? null : _submit,
          child: _saving
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Change'),
        ),
      ],
    );
  }
}

class _DeleteAccountDialog extends StatefulWidget {
  const _DeleteAccountDialog();

  @override
  State<_DeleteAccountDialog> createState() => _DeleteAccountDialogState();
}

class _DeleteAccountDialogState extends State<_DeleteAccountDialog> {
  final _password = TextEditingController();
  bool _obscure = true;
  String? _error;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  void _confirm() {
    if (_password.text.isEmpty) {
      setState(() => _error = 'Enter your current password.');
      return;
    }
    Navigator.of(context).pop(_password.text);
  }

  @override
  Widget build(BuildContext context) {
    final danger = Theme.of(context).colorScheme.error;
    return AlertDialog(
      title: const Text('Delete account?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'This permanently removes your account, activities and goals. '
            'This action cannot be undone.',
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _password,
            obscureText: _obscure,
            autofillHints: const [AutofillHints.password],
            onSubmitted: (_) => _confirm(),
            decoration: InputDecoration(
              labelText: 'Current password',
              border: const OutlineInputBorder(),
              suffixIcon: IconButton(
                icon: Icon(
                  _obscure
                      ? Icons.visibility_outlined
                      : Icons.visibility_off_outlined,
                ),
                onPressed: () => setState(() => _obscure = !_obscure),
              ),
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(_error!, style: TextStyle(color: danger)),
          ],
          const SizedBox(height: 8),
          Text(
            'We ask for your password so a stolen session cannot delete your data.',
            style: Theme.of(context).textTheme.labelSmall,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: danger),
          onPressed: _confirm,
          child: const Text('Delete everything'),
        ),
      ],
    );
  }
}

class _TimezoneDialog extends StatelessWidget {
  const _TimezoneDialog({required this.current});

  final String? current;

  static const _zones = <String>[
    'UTC',
    'Africa/Lagos',
    'Africa/Nairobi',
    'Africa/Johannesburg',
    'America/New_York',
    'America/Chicago',
    'America/Denver',
    'America/Los_Angeles',
    'America/Sao_Paulo',
    'Asia/Dubai',
    'Asia/Kolkata',
    'Asia/Shanghai',
    'Asia/Singapore',
    'Asia/Tokyo',
    'Australia/Sydney',
    'Europe/London',
    'Europe/Paris',
    'Europe/Berlin',
    'Europe/Madrid',
    'Europe/Rome',
    'Europe/Amsterdam',
    'Europe/Stockholm',
    'Europe/Warsaw',
    'Europe/Istanbul',
    'Pacific/Auckland',
  ];

  @override
  Widget build(BuildContext context) {
    final zones = <String>[
      if (current != null && current!.isNotEmpty && !_zones.contains(current))
        current!,
      ..._zones,
    ];
    return AlertDialog(
      title: const Text('Timezone'),
      content: SizedBox(
        width: double.maxFinite,
        height: 360,
        child: ListView.builder(
          itemCount: zones.length,
          itemBuilder: (context, index) {
            final zone = zones[index];
            return ListTile(
              dense: true,
              title: Text(zone),
              trailing: zone == current
                  ? const Icon(Icons.check, size: 18)
                  : null,
              onTap: () => Navigator.of(context).pop(zone),
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}
