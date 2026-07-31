import 'package:flutter/material.dart';
import 'package:googleapis/calendar/v3.dart' as cal;
import '../services/calendar_service.dart';
import '../theme/app_colors.dart';

/// Note: the state class is public (not `_SecretaryTabState`) so
/// MainTabNavigator can hold a GlobalKey to it and call [refresh] after the
/// app-wide "Ask Octo" chat adds/changes a calendar event from any tab.
///
/// The wake-word listener and voice capture used to live here; they now
/// live in MainTabNavigator, since a real command (not just the fixed
/// 9pm-event trigger) needs the same routing the chat sheet uses, and can
/// touch either this tab or the Notes tab depending on what was said.
class SecretaryTab extends StatefulWidget {
  final String esp32Ip;
  const SecretaryTab({super.key, required this.esp32Ip});

  @override
  State<SecretaryTab> createState() => SecretaryTabState();
}

class SecretaryTabState extends State<SecretaryTab> {
  static const List<int> _reminderOptions = [5, 10, 15, 30, 60];

  late final CalendarService _calendarService;

  List<cal.Event> _events = [];
  bool _isLoading = false;

  @override
  void initState() {
    super.initState();
    _calendarService = CalendarService();
    _fetchTodaySchedule();
  }

  /// Called by MainTabNavigator after the global "Ask Octo" chat makes a
  /// calendar change, so this list reflects it without a manual sync tap.
  void refresh() => _fetchTodaySchedule();

  /// Opens a dialog letting the user change the reminder on an event that's
  /// already on the calendar, or delete it outright.
  Future<void> _showEditReminderDialog(cal.Event event) async {
    if (event.id == null) return;

    final overrides = event.reminders?.overrides;
    final currentReminder = (overrides != null && overrides.isNotEmpty)
        ? (overrides.first.minutes ?? 15)
        : 15;
    int selected = _reminderOptions.contains(currentReminder) ? currentReminder : 15;

    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (dialogContext, setDialogState) {
            return AlertDialog(
              backgroundColor: AppColors.surface,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              title: Text(
                event.summary ?? "Event",
                style: const TextStyle(color: AppColors.labelPrimary, fontSize: 16, fontWeight: FontWeight.w600),
              ),
              content: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text("Remind me:", style: TextStyle(color: AppColors.labelSecondary)),
                  const SizedBox(width: 12),
                  DropdownButton<int>(
                    value: selected,
                    dropdownColor: AppColors.surfaceElevated,
                    style: const TextStyle(color: AppColors.labelPrimary),
                    underline: const SizedBox(),
                    items: _reminderOptions
                        .map((m) => DropdownMenuItem(value: m, child: Text("$m min before")))
                        .toList(),
                    onChanged: (val) {
                      if (val != null) setDialogState(() => selected = val);
                    },
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () async {
                    final confirmed = await showDialog<bool>(
                      context: dialogContext,
                      builder: (confirmContext) => AlertDialog(
                        backgroundColor: AppColors.surface,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                        title: const Text("Delete event?", style: TextStyle(color: AppColors.labelPrimary)),
                        content: Text(
                          'Remove "${event.summary ?? 'this event'}" from your calendar?',
                          style: const TextStyle(color: AppColors.labelSecondary),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.of(confirmContext).pop(false),
                            child: const Text("Cancel", style: TextStyle(color: AppColors.labelTertiary)),
                          ),
                          TextButton(
                            onPressed: () => Navigator.of(confirmContext).pop(true),
                            child: const Text("Delete", style: TextStyle(color: AppColors.danger)),
                          ),
                        ],
                      ),
                    );
                    if (confirmed == true && dialogContext.mounted) {
                      Navigator.of(dialogContext).pop({'action': 'delete'});
                    }
                  },
                  child: const Text("Delete", style: TextStyle(color: AppColors.danger)),
                ),
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(null),
                  child: const Text("Cancel", style: TextStyle(color: AppColors.labelTertiary)),
                ),
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop({'action': 'save', 'reminderMinutes': selected}),
                  child: const Text("Save", style: TextStyle(color: AppColors.accent)),
                ),
              ],
            );
          },
        );
      },
    );

    if (result == null) return;

    if (result['action'] == 'delete') {
      try {
        await _calendarService.deleteEvent(event.id!);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Deleted "${event.summary ?? 'event'}".')),
          );
        }
        _fetchTodaySchedule();
      } catch (e) {
        debugPrint("Event delete failed: $e");
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text("Couldn't delete event: ${e.toString().replaceAll('Exception: ', '')}")),
          );
        }
      }
      return;
    }

    final newReminder = result['reminderMinutes'] as int?;
    if (newReminder == null || newReminder == currentReminder) return;

    try {
      await _calendarService.updateEventReminder(eventId: event.id!, reminderMinutes: newReminder);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text("Reminder updated to $newReminder min before.")),
        );
      }
      _fetchTodaySchedule();
    } catch (e) {
      debugPrint("Reminder update failed: $e");
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text("Couldn't update reminder: ${e.toString().replaceAll('Exception: ', '')}")),
        );
      }
    }
  }

  /// Mirrors the mapping CommandProcessor writes in _priorityColorId - "11"
  /// (Tomato) means Octo judged this event high priority, "8" (Graphite)
  /// means low. Anything else (unset, or a color the user picked by hand in
  /// Google Calendar) falls back to the app's normal accent stripe rather
  /// than guessing at a priority that was never actually assigned.
  Color _priorityStripeColor(cal.Event event) {
    switch (event.colorId) {
      case '11':
        return AppColors.danger;
      case '8':
        return AppColors.labelQuaternary;
      default:
        return AppColors.accent;
    }
  }

  Future<void> _fetchTodaySchedule() async {
    setState(() => _isLoading = true);
    try {
      final events = await _calendarService.fetchTodayEvents();
      setState(() => _events = events);
    } catch (e) {
      debugPrint("Calendar Sync Error: $e");
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return RefreshIndicator(
      color: AppColors.accent,
      backgroundColor: AppColors.surface,
      onRefresh: _fetchTodaySchedule,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 24, 20, 100),
        children: [
          Text("Schedule", style: Theme.of(context).textTheme.headlineLarge),
          const SizedBox(height: 4),
          Row(
            children: [
              Icon(_isLoading ? Icons.sync : Icons.calendar_today_rounded, size: 14, color: AppColors.labelTertiary),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  "Tap an event to change its reminder or delete it.",
                  style: TextStyle(color: AppColors.labelTertiary, fontSize: 13),
                ),
              ),
            ],
          ),
          const SizedBox(height: 24),
          if (_events.isEmpty)
            Container(
              padding: const EdgeInsets.all(28),
              decoration: BoxDecoration(
                color: AppColors.surface,
                borderRadius: BorderRadius.circular(20),
              ),
              child: const Center(
                child: Text(
                  "Nothing on today's calendar.\nPull down to refresh, or ask Octo to add something.",
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppColors.labelTertiary),
                ),
              ),
            )
          else
            ...List.generate(_events.length, (index) {
              final event = _events[index];
              final start = event.start?.dateTime?.toLocal();
              final timeStr = start != null
                  ? "${start.hour % 12 == 0 ? 12 : start.hour % 12}:${start.minute.toString().padLeft(2, '0')} ${start.hour >= 12 ? 'PM' : 'AM'}"
                  : "All day";

              return Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Material(
                  color: AppColors.surface,
                  borderRadius: BorderRadius.circular(18),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(18),
                    onTap: () => _showEditReminderDialog(event),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                      child: Row(
                        children: [
                          Container(
                            width: 4,
                            height: 36,
                            decoration: BoxDecoration(
                              color: _priorityStripeColor(event),
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  event.summary ?? "Untitled Event",
                                  style: const TextStyle(
                                    color: AppColors.labelPrimary,
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(timeStr, style: const TextStyle(color: AppColors.labelTertiary, fontSize: 13)),
                              ],
                            ),
                          ),
                          const Icon(Icons.chevron_right_rounded, color: AppColors.labelQuaternary),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            }),
        ],
      ),
    );
  }
}