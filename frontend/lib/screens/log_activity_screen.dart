import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/activity_api.dart';
import '../services/api_service.dart';
import '../services/error_messages.dart';

const _order = ['transport', 'electricity', 'water', 'waste'];

const _icons = <String, IconData>{
  'transport': Icons.directions_car_outlined,
  'electricity': Icons.bolt_outlined,
  'water': Icons.water_drop_outlined,
  'waste': Icons.delete_outline,
};

const _labels = <String, String>{
  'transport': 'Transport',
  'electricity': 'Electricity',
  'water': 'Water',
  'waste': 'Waste',
};

String _pretty(String value) {
  final text = value.replaceAll('_', ' ');

  if (text.isEmpty) return text;

  return text[0].toUpperCase() + text.substring(1);
}

String _fmtNum(num value) {
  return value
      .toStringAsFixed(2)
      .replaceFirst(RegExp(r'\.?0+$'), '');
}

String _iso(DateTime date) {
  return '${date.year.toString().padLeft(4, '0')}-'
      '${date.month.toString().padLeft(2, '0')}-'
      '${date.day.toString().padLeft(2, '0')}';
}

/// Log a new activity or edit an existing activity.
class LogActivityScreen extends StatefulWidget {
  final Map<String, dynamic>? existing;

  const LogActivityScreen({
    super.key,
    this.existing,
  });

  @override
  State<LogActivityScreen> createState() =>
      _LogActivityScreenState();
}

class _LogActivityScreenState extends State<LogActivityScreen> {
  final _formKey = GlobalKey<FormState>();
  final _quantity = TextEditingController();

  Map<String, Map<String, dynamic>>? _options;

  String? _category;
  String? _type;

  DateTime _date = DateUtils.dateOnly(DateTime.now());

  bool _loadingOptions = true;
  bool _saving = false;

  String? _error;

  bool get _editing => widget.existing != null;

  /// Returns the available types for a category.
  ///
  /// Malformed or missing API data produces an empty list instead
  /// of causing an exception.
  List<String> _typesFor(String category) {
    final categoryOptions = _options?[category];
    final rawTypes = categoryOptions?['types'];

    if (rawTypes is! List) {
      return [];
    }

    return rawTypes
        .whereType<String>()
        .where((type) => type.trim().isNotEmpty)
        .toList();
  }

  /// Categories are displayed in a consistent order.
  ///
  /// Categories without valid activity types are excluded.
  List<String> get _categories {
    final options = _options;

    if (options == null) {
      return [];
    }

    return _order.where((category) {
      return options.containsKey(category) &&
          _typesFor(category).isNotEmpty;
    }).toList();
  }

  @override
  void initState() {
    super.initState();
    _loadOptions();
  }

  @override
  void dispose() {
    _quantity.dispose();
    super.dispose();
  }

  Future<void> _loadOptions() async {
    if (mounted) {
      setState(() {
        _loadingOptions = true;
        _error = null;
      });
    }

    try {
      final api = context.read<ApiService>();
      final options = await api.getActivityOptions();

      if (!mounted) return;

      setState(() {
        _options = options;

        final categories = _categories;

        if (categories.isEmpty) {
          _category = null;
          _type = null;
          _error =
              'No activity categories are currently available. '
              'Please try again later.';
          _loadingOptions = false;
          return;
        }

        final existing = widget.existing;

        final existingCategory = existing?['category'];

        if (existingCategory is String &&
            categories.contains(existingCategory)) {
          _category = existingCategory;
        } else {
          _category = categories.first;
        }

        final types = _typesFor(_category!);
        final existingType = existing?['type'];

        if (existingType is String &&
            types.contains(existingType)) {
          _type = existingType;
        } else {
          _type = types.first;
        }

        final existingQuantity = existing?['quantity'];

        if (existingQuantity is num &&
            existingQuantity.isFinite) {
          _quantity.text = _fmtNum(existingQuantity);
        } else {
          _quantity.clear();
        }

        final existingDate = existing?['date'];

        if (existingDate is String) {
          final parsedDate = DateTime.tryParse(existingDate);

          if (parsedDate != null) {
            final parsedDay = DateUtils.dateOnly(parsedDate);
            final today = DateUtils.dateOnly(DateTime.now());

            // Prevent an existing future date from breaking
            // the date picker.
            _date = parsedDay.isAfter(today) ? today : parsedDay;
          } else {
            _date = DateUtils.dateOnly(DateTime.now());
          }
        } else {
          _date = DateUtils.dateOnly(DateTime.now());
        }

        _loadingOptions = false;
        _error = null;
      });
    } on ApiException catch (error) {
      if (!mounted) return;

      setState(() {
        _error = friendlyError(error);
        _loadingOptions = false;
      });
    } catch (_) {
      if (!mounted) return;

      setState(() {
        _error = 'Unable to load activity options. '
            'Please check your connection and try again.';
        _loadingOptions = false;
      });
    }
  }

  void _selectCategory(String category) {
    final types = _typesFor(category);

    if (types.isEmpty) {
      return;
    }

    setState(() {
      _category = category;
      _type = types.first;
      _error = null;
    });
  }

  Future<void> _pickDate() async {
    final today = DateUtils.dateOnly(DateTime.now());

    final picked = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateTime(1900),
      lastDate: today,
    );

    if (!mounted || picked == null) {
      return;
    }

    setState(() {
      _date = DateUtils.dateOnly(picked);
    });
  }

  String _dateLabel() {
    final today = DateUtils.dateOnly(DateTime.now());

    final selectedDate = DateUtils.dateOnly(_date);

    if (selectedDate == today) {
      return 'Today (${_iso(_date)})';
    }

    return _iso(_date);
  }

  Future<void> _save() async {
    if (_saving || _loadingOptions) {
      return;
    }

    if (!_formKey.currentState!.validate()) {
      return;
    }

    final category = _category;
    final type = _type;

    if (category == null ||
        type == null ||
        !_categories.contains(category) ||
        !_typesFor(category).contains(type)) {
      setState(() {
        _error = 'Please select a valid activity category and type.';
      });
      return;
    }
 
    final quantity = double.tryParse(
      _quantity.text.trim().replaceAll(',', '.'),
    );

    if (quantity == null ||
        !quantity.isFinite ||
        quantity <= 0 ||
        quantity > 1000000) {
      setState(() {
        _error = 'Please enter a valid quantity.';
      });

      return;
    }

    setState(() {
      _saving = true;
      _error = null;
    });

    try {
      final api = context.read<ApiService>();

      final Map<String, dynamic> activity;

      if (_editing) {
        final id = widget.existing?['id'];

        if (id is! num) {
          throw const FormatException(
            'The existing activity has an invalid ID.',
          );
        }

        activity = await api.updateActivity(
          id.toInt(),
          category: category,
          type: type,
          quantity: quantity,
          date: _iso(_date),
        );
      } else {
        activity = await api.createActivity(
          category: category,
          type: type,
          quantity: quantity,
          date: _iso(_date),
        );
      }

      if (!mounted) return;

      final rawCo2 = activity['co2_kg'];

      final co2Message = rawCo2 is num && rawCo2.isFinite
          ? ' That is about ${rawCo2.toStringAsFixed(2)} kg CO₂.'
          : '';

      final verb = _editing ? 'Updated' : 'Logged';

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('$verb successfully.$co2Message'),
        ),
      );

      Navigator.of(context).pop(true);
    } on ApiException catch (error) {
      if (!mounted) return;

      setState(() {
        _error = friendlyError(error);
      });
    } on FormatException {
      if (!mounted) return;

      setState(() {
        _error = 'The activity data is invalid. '
            'Please check the activity and try again.';
      });
    } catch (_) {
      if (!mounted) return;

      setState(() {
        _error = 'Something went wrong while saving your activity. '
            'Please try again.';
      });
    } finally {
      if (mounted && _saving) {
        setState(() {
          _saving = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _editing ? 'Edit activity' : 'Log activity',
        ),
      ),
      body: _loadingOptions
          ? const Center(
              child: CircularProgressIndicator(),
            )
          : _options == null ||
                  _categories.isEmpty ||
                  _category == null ||
                  _type == null
              ? _errorView()
              : _form(context),
    );
  }

  Widget _errorView() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.cloud_off_outlined,
              size: 44,
            ),
            const SizedBox(height: 16),
            Text(
              _error ?? 'Could not load the activity options.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _loadingOptions ? null : _loadOptions,
              icon: const Icon(Icons.refresh),
              label: const Text('Try again'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _form(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    final categoryOptions = _options![_category];

    final unit = categoryOptions?['unit'] is String
        ? categoryOptions!['unit'] as String
        : '';

    final types = _typesFor(_category!);

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            maxWidth: 480,
          ),
          child: Form(
            key: _formKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Category',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 8),

                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final category in _categories)
                      ChoiceChip(
                        avatar: Icon(
                          _icons[category] ??
                              Icons.category_outlined,
                          size: 18,
                        ),
                        label: Text(
                          _labels[category] ?? _pretty(category),
                        ),
                        selected: category == _category,
                        onSelected: _saving
                            ? null
                            : (_) => _selectCategory(category),
                      ),
                  ],
                ),

                const SizedBox(height: 20),

                DropdownButtonFormField<String>(
                  key: ValueKey(_category),
                  initialValue: _type,
                  decoration: const InputDecoration(
                    labelText: 'Type',
                    border: OutlineInputBorder(),
                  ),
                  items: [
                    for (final type in types)
                      DropdownMenuItem<String>(
                        value: type,
                        child: Text(_pretty(type)),
                      ),
                  ],
                  onChanged: _saving
                      ? null
                      : (value) {
                          if (value == null) return;

                          setState(() {
                            _type = value;
                          });
                        },
                  validator: (value) {
                    if (value == null || !types.contains(value)) {
                      return 'Please select a valid activity type';
                    }

                    return null;
                  },
                ),

                const SizedBox(height: 16),

                TextFormField(
                  controller: _quantity,
                  enabled: !_saving,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  onFieldSubmitted: (_) => _save(),
                  decoration: InputDecoration(
                    labelText: 'Amount',
                    suffixText: unit,
                    border: const OutlineInputBorder(),
                  ),
                  validator: (value) {
                    final text = (value ?? '').trim();

                    if (text.isEmpty) {
                      return 'Enter an amount';
                    }

                    final parsed = double.tryParse(
                      text.replaceAll(',', '.'),
                    );

                    if (parsed == null || !parsed.isFinite) {
                      return 'Enter a valid number';
                    }

                    if (parsed <= 0) {
                      return 'Must be a positive number';
                    }

                    if (parsed > 1000000) {
                      return 'That number is too large';
                    }

                    return null;
                  },
                ),

                const SizedBox(height: 16),

                OutlinedButton.icon(
                  onPressed: _saving ? null : _pickDate,
                  icon: const Icon(
                    Icons.calendar_today_outlined,
                  ),
                  label: Text(_dateLabel()),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      vertical: 16,
                    ),
                  ),
                ),

                if (_error != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    _error!,
                    style: TextStyle(
                      color: scheme.error,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ],

                const SizedBox(height: 24),

                FilledButton(
                  onPressed: _saving ? null : _save,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: 14,
                    ),
                    child: _saving
                        ? const SizedBox(
                            height: 20,
                            width: 20,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                            ),
                          )
                        : Text(
                            _editing
                                ? 'Save changes'
                                : 'Save',
                          ),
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
