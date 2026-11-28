import 'package:flutter/cupertino.dart'
    show CupertinoDatePicker, CupertinoDatePickerMode;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../models/deadline.dart';
import 'deadline_tag.dart';
import 'selection_sheet.dart';
import 'timetable_format.dart';

enum _DueMode { dateTime, remaining, none }

class DeadlineEditPage extends StatefulWidget {
  const DeadlineEditPage({super.key, this.initial, this.tagOptions = const []});

  final Deadline? initial;

  /// 已有标签，用于快速填入。
  final List<String> tagOptions;

  @override
  State<DeadlineEditPage> createState() => _DeadlineEditPageState();
}

class _DeadlineEditPageState extends State<DeadlineEditPage> {
  late final TextEditingController _titleController;
  late final TextEditingController _noteController;
  late final TextEditingController _tagController;
  late final TextEditingController _daysController;
  late final TextEditingController _hoursController;
  late final TextEditingController _minutesController;
  late DateTime _dueAt;
  String? _courseName;
  late final List<String> _tagOptions;
  final Set<String> _selectedTags = {};
  _DueMode _mode = _DueMode.dateTime;
  Duration _remaining = Duration.zero;

  /// -1 = 不提醒，0 = 准时，正数 = 提前分钟数。
  int _reminderChoice = 0;
  static const _reminderOptions = [
    (-1, '不提醒'),
    (0, '截止时提醒'),
    (10, '提前 10 分钟'),
    (60, '提前 1 小时'),
    (1440, '提前 1 天'),
  ];
  String? _titleError;
  String? _durationError;

  static const List<(String, Duration)> _presets = [
    ('30 分钟', Duration(minutes: 30)),
    ('1 小时', Duration(hours: 1)),
    ('3 小时', Duration(hours: 3)),
    ('1 天', Duration(days: 1)),
    ('3 天', Duration(days: 3)),
    ('1 周', Duration(days: 7)),
    ('1 个月', Duration(days: 30)),
  ];

  bool get _isEditing => widget.initial != null;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _titleController = TextEditingController(text: widget.initial?.title ?? '');
    _noteController = TextEditingController(text: widget.initial?.note ?? '');
    _tagController = TextEditingController();
    _daysController = TextEditingController(text: '0');
    _hoursController = TextEditingController(text: '0');
    _minutesController = TextEditingController(text: '0');
    final initialDue = widget.initial?.dueAt;
    _dueAt = initialDue ?? DateTime(now.year, now.month, now.day, 23, 59);
    _mode = widget.initial != null && initialDue == null
        ? _DueMode.none
        : _DueMode.dateTime;
    _reminderChoice = widget.initial == null
        ? 0
        : (widget.initial?.reminderOffsetMinutes ?? -1);
    _courseName = widget.initial?.courseName;
    _selectedTags.addAll(widget.initial?.tags ?? const []);
    final extraTags = <String>{...widget.tagOptions, ..._selectedTags}
      ..removeAll(defaultDeadlineTags);
    _tagOptions = [...defaultDeadlineTags, ...(extraTags.toList()..sort())];
  }

  @override
  void dispose() {
    _titleController.dispose();
    _noteController.dispose();
    _tagController.dispose();
    _daysController.dispose();
    _hoursController.dispose();
    _minutesController.dispose();
    super.dispose();
  }

  DateTime _nowToMinute() {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day, now.hour, now.minute);
  }

  void _setMode(_DueMode mode) {
    if (mode == _mode) return;
    setState(() {
      if (mode == _DueMode.none) {
        _mode = mode;
        return;
      }
      if (mode == _DueMode.remaining) {
        _remaining = Duration.zero;
        _durationError = null;
        _syncRemainingControllers();
      }
      _mode = mode;
    });
  }

  void _syncRemainingControllers() {
    _daysController.text = '${_remaining.inDays}';
    _hoursController.text = '${_remaining.inHours % 24}';
    _minutesController.text = '${_remaining.inMinutes % 60}';
  }

  void _applyPreset(Duration duration) {
    setState(() {
      _remaining = duration;
      _dueAt = _nowToMinute().add(duration);
      _durationError = null;
      _syncRemainingControllers();
    });
  }

  void _onCustomDurationChanged() {
    final days = (int.tryParse(_daysController.text.trim()) ?? 0)
        .clamp(0, 3650)
        .toInt();
    final hours = int.tryParse(_hoursController.text.trim()) ?? 0;
    final minutes = int.tryParse(_minutesController.text.trim()) ?? 0;
    final duration = Duration(days: days, hours: hours, minutes: minutes);
    setState(() {
      _remaining = duration;
      if (duration > Duration.zero) {
        _dueAt = _nowToMinute().add(duration);
        _durationError = null;
      }
    });
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final today = DateUtils.dateOnly(now);
    var selected = DateUtils.dateOnly(_dueAt);
    var calendarKey = 0;
    final first = DateTime(now.year - 1);
    final last = DateTime(now.year + 6, 12, 31);
    final picked = await showDialog<DateTime>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) {
          final theme = Theme.of(context);
          return AlertDialog(
            title: const Text('选择截止日期'),
            contentPadding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            content: SizedBox(
              width: 340,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      formatDate(selected),
                      style: theme.textTheme.headlineSmall?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      children: [
                        for (final item in [
                          ('今天', today),
                          ('明天', today.add(const Duration(days: 1))),
                          ('下周', today.add(Duration(days: 8 - today.weekday))),
                        ])
                          ChoiceChip(
                            label: Text(item.$1),
                            selected: DateUtils.isSameDay(selected, item.$2),
                            onSelected: (_) => setDialogState(() {
                              selected = item.$2;
                              calendarKey++;
                            }),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    CalendarDatePicker(
                      key: ValueKey(calendarKey),
                      initialDate: selected,
                      firstDate: selected.isBefore(first) ? selected : first,
                      lastDate: selected.isAfter(last) ? selected : last,
                      currentDate: today,
                      onDateChanged: (date) =>
                          setDialogState(() => selected = date),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, selected),
                child: const Text('确定'),
              ),
            ],
          );
        },
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _dueAt = DateTime(
        picked.year,
        picked.month,
        picked.day,
        _dueAt.hour,
        _dueAt.minute,
      );
    });
  }

  Future<void> _pickTime() async {
    final picked = await showDialog<TimeOfDay>(
      context: context,
      builder: (context) =>
          _DeadlineTimeDialog(initial: TimeOfDay.fromDateTime(_dueAt)),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _dueAt = DateTime(
        _dueAt.year,
        _dueAt.month,
        _dueAt.day,
        picked.hour,
        picked.minute,
      );
    });
  }

  void _addCustomTag() {
    final tag = _tagController.text.trim();
    if (tag.isEmpty) return;
    setState(() {
      if (!_tagOptions.contains(tag)) _tagOptions.add(tag);
      _selectedTags.add(tag);
      _tagController.clear();
    });
  }

  void _save() {
    final title = _titleController.text.trim();
    if (title.isEmpty) {
      setState(() => _titleError = '请填写标题');
      return;
    }
    if (_mode == _DueMode.remaining && _remaining <= Duration.zero) {
      setState(() => _durationError = '请选择大于 0 的剩余时长');
      return;
    }

    final now = DateTime.now();
    final note = _noteController.text.trim();
    final tags = [
      for (final tag in _tagOptions)
        if (_selectedTags.contains(tag)) tag,
    ];
    final hasDue = _mode != _DueMode.none;
    final deadline = Deadline(
      id: widget.initial?.id ?? const Uuid().v4(),
      title: title,
      dueAt: hasDue ? _dueAt : null,
      courseName: _courseName,
      note: note.isEmpty ? null : note,
      tags: tags,
      reminderOffsetMinutes: !hasDue || _reminderChoice < 0
          ? null
          : _reminderChoice,
      completed: widget.initial?.completed ?? false,
      createdAt: widget.initial?.createdAt ?? now,
      updatedAt: now,
      source: widget.initial?.source ?? DeadlineSource.manual,
      externalId: widget.initial?.externalId,
    );
    Navigator.of(context).pop(deadline);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: Text(_isEditing ? '编辑日程' : '新增日程'),
        actions: [TextButton(onPressed: _save, child: const Text('保存'))],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                TextField(
                  controller: _titleController,
                  autofocus: !_isEditing,
                  textInputAction: TextInputAction.next,
                  maxLength: 60,
                  onChanged: (_) {
                    if (_titleError != null) setState(() => _titleError = null);
                  },
                  decoration: InputDecoration(
                    labelText: '标题',
                    hintText: '例如：提交高等数学作业',
                    errorText: _titleError,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                SegmentedButton<_DueMode>(
                  segments: const [
                    ButtonSegment(
                      value: _DueMode.dateTime,
                      label: Text('按日期时间'),
                    ),
                    ButtonSegment(
                      value: _DueMode.remaining,
                      label: Text('按剩余时长'),
                    ),
                    ButtonSegment(value: _DueMode.none, label: Text('无截止')),
                  ],
                  selected: {_mode},
                  showSelectedIcon: false,
                  onSelectionChanged: (selection) => _setMode(selection.first),
                ),
                const SizedBox(height: 12),
                if (_mode == _DueMode.dateTime) ...[
                  _buildDateTimeCard(),
                  const SizedBox(height: 8),
                  Text(
                    formatDueLabel(_dueAt),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ] else if (_mode == _DueMode.remaining)
                  _buildRemainingCard(theme)
                else
                  Text(
                    '这类日程不会过期，也不会发送提醒。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                if (_mode != _DueMode.none) ...[
                  const SizedBox(height: 16),
                  InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () async {
                      final value = await showSingleSelectionSheet<int>(
                        context: context,
                        title: '提醒时间',
                        selected: _reminderChoice,
                        options: _reminderOptions,
                      );
                      if (value != null && mounted) {
                        setState(() => _reminderChoice = value);
                      }
                    },
                    child: InputDecorator(
                      decoration: const InputDecoration(
                        labelText: '提醒',
                        border: OutlineInputBorder(),
                        prefixIcon: Icon(Icons.notifications_none),
                        suffixIcon: Icon(Icons.expand_more),
                      ),
                      child: Text(
                        _reminderOptions
                            .firstWhere((item) => item.$1 == _reminderChoice)
                            .$2,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                Text('标签（可多选）', style: theme.textTheme.titleSmall),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final tag in _tagOptions)
                      FilterChip(
                        label: Text(tag),
                        selected: _selectedTags.contains(tag),
                        onSelected: (selected) {
                          setState(() {
                            if (selected) {
                              _selectedTags.add(tag);
                            } else {
                              _selectedTags.remove(tag);
                            }
                          });
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _tagController,
                        inputFormatters: [LengthLimitingTextInputFormatter(20)],
                        textInputAction: TextInputAction.done,
                        onSubmitted: (_) => _addCustomTag(),
                        decoration: const InputDecoration(
                          labelText: '自定义标签',
                          hintText: '输入后点添加',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: _addCustomTag,
                      child: const Text('添加'),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: _noteController,
                  minLines: 3,
                  maxLines: 5,
                  maxLength: 300,
                  decoration: const InputDecoration(
                    labelText: '备注（可选）',
                    alignLabelWithHint: true,
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDateTimeCard() {
    return Card(
      child: Column(
        children: [
          ListTile(
            leading: const Icon(Icons.event_outlined),
            title: const Text('截止日期'),
            subtitle: Text(
              formatDate(_dueAt),
              style: Theme.of(context).textTheme.titleLarge,
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: _pickDate,
          ),
          const Divider(height: 1),
          ListTile(
            leading: const Icon(Icons.schedule),
            title: const Text('截止时间'),
            subtitle: Text(
              formatMinutes(_dueAt.hour * 60 + _dueAt.minute),
              style: Theme.of(context).textTheme.titleLarge,
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: _pickTime,
          ),
        ],
      ),
    );
  }

  Widget _buildRemainingCard(ThemeData theme) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('剩余时长', style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final preset in _presets)
                  ChoiceChip(
                    label: Text(preset.$1),
                    selected: _remaining == preset.$2,
                    onSelected: (_) => _applyPreset(preset.$2),
                  ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(child: _durationField(_daysController, '天')),
                const SizedBox(width: 8),
                Expanded(child: _durationField(_hoursController, '小时')),
                const SizedBox(width: 8),
                Expanded(child: _durationField(_minutesController, '分钟')),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              _remaining > Duration.zero ? formatDueMoment(_dueAt) : '请选择剩余时长',
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 4),
            Text(
              '选择时长后立即换算成固定截止时间。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            if (_durationError != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  _durationError!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _durationField(TextEditingController controller, String label) {
    return TextField(
      controller: controller,
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
        isDense: true,
      ),
      onChanged: (_) => _onCustomDurationChanged(),
    );
  }
}

class _DeadlineTimeDialog extends StatefulWidget {
  const _DeadlineTimeDialog({required this.initial});

  final TimeOfDay initial;

  @override
  State<_DeadlineTimeDialog> createState() => _DeadlineTimeDialogState();
}

class _DeadlineTimeDialogState extends State<_DeadlineTimeDialog> {
  late TimeOfDay _selected = widget.initial;
  late final _hour = TextEditingController(text: _twoDigits(_selected.hour));
  late final _minute = TextEditingController(
    text: _twoDigits(_selected.minute),
  );
  bool _typing = false;
  int _wheelKey = 0;
  String? _error;

  String _twoDigits(int value) => value.toString().padLeft(2, '0');

  @override
  void dispose() {
    _hour.dispose();
    _minute.dispose();
    super.dispose();
  }

  void _select(TimeOfDay time, {bool resetWheel = true}) {
    setState(() {
      _selected = time;
      _hour.text = _twoDigits(time.hour);
      _minute.text = _twoDigits(time.minute);
      _error = null;
      if (resetWheel) _wheelKey++;
    });
  }

  bool _readInput() {
    final hour = int.tryParse(_hour.text);
    final minute = int.tryParse(_minute.text);
    if (hour == null ||
        hour < 0 ||
        hour > 23 ||
        minute == null ||
        minute < 0 ||
        minute > 59) {
      setState(() => _error = '请输入有效的 24 小时时间');
      return false;
    }
    _select(TimeOfDay(hour: hour, minute: minute));
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: const Text('选择截止时间'),
      content: SizedBox(
        width: 300,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '${_twoDigits(_selected.hour)}:${_twoDigits(_selected.minute)}',
                style: theme.textTheme.headlineMedium?.copyWith(
                  color: theme.colorScheme.primary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(height: 12),
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(
                    value: false,
                    label: Text('滚轮'),
                    icon: Icon(Icons.schedule),
                  ),
                  ButtonSegment(
                    value: true,
                    label: Text('输入'),
                    icon: Icon(Icons.keyboard_outlined),
                  ),
                ],
                selected: {_typing},
                showSelectedIcon: false,
                onSelectionChanged: (values) {
                  if (_typing && !_readInput()) return;
                  setState(() => _typing = values.first);
                },
              ),
              const SizedBox(height: 12),
              if (_typing)
                Row(
                  children: [
                    Expanded(child: _timeField(_hour, '小时')),
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 8),
                      child: Text(':'),
                    ),
                    Expanded(child: _timeField(_minute, '分钟')),
                  ],
                )
              else
                SizedBox(
                  height: 160,
                  child: CupertinoDatePicker(
                    key: ValueKey(_wheelKey),
                    mode: CupertinoDatePickerMode.time,
                    use24hFormat: true,
                    initialDateTime: DateTime(
                      2026,
                      1,
                      1,
                      _selected.hour,
                      _selected.minute,
                    ),
                    onDateTimeChanged: (date) => _select(
                      TimeOfDay.fromDateTime(date),
                      resetWheel: false,
                    ),
                  ),
                ),
              if (_error != null)
                Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                children: [
                  for (final time in [
                    const TimeOfDay(hour: 12, minute: 0),
                    const TimeOfDay(hour: 18, minute: 0),
                    const TimeOfDay(hour: 23, minute: 59),
                  ])
                    ChoiceChip(
                      label: Text(
                        '${_twoDigits(time.hour)}:${_twoDigits(time.minute)}',
                      ),
                      selected: _selected == time,
                      onSelected: (_) => _select(time),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            if (!_typing || _readInput()) Navigator.pop(context, _selected);
          },
          child: const Text('确定'),
        ),
      ],
    );
  }

  Widget _timeField(TextEditingController controller, String label) =>
      TextField(
        controller: controller,
        keyboardType: TextInputType.number,
        textAlign: TextAlign.center,
        inputFormatters: [
          FilteringTextInputFormatter.digitsOnly,
          LengthLimitingTextInputFormatter(2),
        ],
        decoration: InputDecoration(
          labelText: label,
          border: const OutlineInputBorder(),
        ),
      );
}
