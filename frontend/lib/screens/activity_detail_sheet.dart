import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/history_provider.dart';
import '../providers/settings_provider.dart';
import '../theme/app_theme.dart';
import '../widgets/eco_meta.dart';
import '../widgets/eco_widgets.dart';
import 'log_activity_screen.dart';

/// What the user chose to do with an activity.
sealed class ActivityAction {
  const ActivityAction();
}

class EditActivity extends ActivityAction {
  const EditActivity(this.draft);
  final ActivityDraft draft;
}

class DeleteActivity extends ActivityAction {
  const DeleteActivity();
}

/// Read-only detail of one logged activity with edit + delete actions.
/// Returns the confirmed action for the caller to carry out, or null.
Future<ActivityAction?> showActivityDetailSheet(
  BuildContext context, {
  required Map<String, dynamic> activity,
}) {
  return showModalBottomSheet<ActivityAction>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => _ActivityDetailSheet(activity: activity),
  );
}

class _ActivityDetailSheet extends StatelessWidget {
  const _ActivityDetailSheet({required this.activity});

  final Map<String, dynamic> activity;

  Future<void> _edit(BuildContext context) async {
    final draft = await Navigator.of(context).push<ActivityDraft>(
      MaterialPageRoute(builder: (_) => LogActivityScreen(existing: activity)),
    );
    if (draft == null || !context.mounted) return;
    Navigator.of(context).pop(EditActivity(draft));
  }

  Future<void> _delete(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete activity?'),
        content: const Text('This cannot be undone.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: context.eco.danger,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    Navigator.of(context).pop(const DeleteActivity());
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final settings = context.watch<SettingsProvider>();
    final a = activity;
    final meta = ecoCategory(a['category'] as String?);
    final unit = a['unit'] as String?;
    final quantity = settings.toDisplay(
      (a['quantity'] as num?)?.toDouble() ?? 0,
      unit,
    );

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 480),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: context.hairline,
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                TintedIcon(
                  icon: meta.icon,
                  color: meta.colorOf(context),
                  size: 46,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        ecoTypeLabel(a['type'] as String?),
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        '${meta.label} · ${ecoFormatDate(a['date'] as String?)}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: context.muted,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: _Fact(
                    label: 'Amount',
                    value:
                        '${ecoFormatQty(quantity)} ${settings.displayUnitShort(unit)}',
                  ),
                ),
                Expanded(
                  child: _Fact(
                    label: 'CO₂ logged',
                    value: '${ecoFormatKg(a['co2_kg'] as num?)} kg',
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () => _edit(context),
                    icon: const Icon(Icons.edit_outlined, size: 18),
                    label: const Text('Edit'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: context.eco.danger,
                    ),
                    onPressed: () => _delete(context),
                    icon: const Icon(Icons.delete_outline, size: 18),
                    label: const Text('Delete'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _Fact extends StatelessWidget {
  const _Fact({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label.toUpperCase(),
          style: theme.textTheme.labelSmall?.copyWith(
            letterSpacing: 0.8,
            color: context.muted,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          value,
          style: theme.textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
      ],
    );
  }
}
