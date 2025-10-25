import 'package:flutter/material.dart';
import 'dart:ui';
import 'dart:convert';
import 'package:intl/intl.dart';
import 'package:budgetbuddy/widgets/pressable_neumorphic.dart';
import 'package:budgetbuddy/widgets/app_gradient_background.dart';
import 'package:hive/hive.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import '../../services/notification_service.dart';
import '../../debug/resched_dump_helper.dart';

// Safety cap: Android devices impose a per-UID limit on concurrent alarms (~500).
// Keep a conservative headroom to avoid hitting the platform limit during bulk reschedules.
const int _kMaxConcurrentAlarms = 450;
// Sliding window: only schedule upcoming this-many days at once; persist the rest
// Reduced to 3 days to limit number of scheduled alarms (was 14).
const int _kSlidingWindowDays = 3;

/// Refill scheduled notifications from persisted future plans saved under
/// the Hive keys `reschedule_future_plan_<index>`.
/// This is safe to call after `NotificationService().init()` on app launch.
Future<void> refillScheduledFromPersistedPlans() async {
  final box = await Hive.openBox('budgetBox');
  final now = DateTime.now();
  try {
    final keys = box.keys
        .whereType<String>()
        .where((k) => k.startsWith('reschedule_future_plan_'))
        .toList();
    if (keys.isEmpty) return;
    // Query current pending to know how many we can add
    final pending = await NotificationService().pendingRequests();
    int remainingSlots = _kMaxConcurrentAlarms - pending.length;
    // ignore: avoid_print
    if (kDebugMode)
      print(
        '[ReschedDebug] refill start pending=${pending.length} remainingSlots=$remainingSlots keys=${keys.length}',
      );
    for (final key in keys) {
      if (remainingSlots <= 0) break;
      try {
        final list = box.get(key);
        if (list == null) continue;
        final entries = (list is List)
            ? List<Map<String, dynamic>>.from(list)
            : [];
        final leftovers = <Map<String, dynamic>>[];
        for (final e in entries) {
          if (remainingSlots <= 0) {
            leftovers.add(e);
            continue;
          }
          try {
            final dt = DateTime.tryParse(e['dt'] ?? '');
            if (dt == null) continue;
            // Only schedule entries within the sliding window
            if (dt.isBefore(now) ||
                dt.isAfter(now.add(Duration(days: _kSlidingWindowDays)))) {
              leftovers.add(e);
              continue;
            }
            final id = (e['id'] as dynamic) as int;
            // ignore: avoid_print
            if (kDebugMode)
              print('[ReschedDebug] refill scheduling id=$id dt=$dt from $key');
            await NotificationService().schedule(
              id,
              title: e['title'] as String,
              body: e['body'] as String,
              firstDateTime: dt,
              repeat: RepeatIntervalMode.none,
              payload: e['payload'] as String?,
            );
            remainingSlots--;
          } catch (e) {
            // if scheduling fails, keep the entry for later
            leftovers.add(e as Map<String, dynamic>);
          }
        }
        if (leftovers.isEmpty) {
          await box.delete(key);
        } else {
          await box.put(key, leftovers);
        }
      } catch (e) {
        // ignore: avoid_print
        if (kDebugMode)
          print('[ReschedDebug][ERROR] refill failed for $key: $e');
      }
    }
    // Final debug
    final pending2 = await NotificationService().pendingRequests();
    // ignore: avoid_print
    if (kDebugMode)
      print(
        '[ReschedDebug] refill completed pending_before=${pending.length} pending_after=${pending2.length}',
      );
  } catch (e) {
    // ignore: avoid_print
    if (kDebugMode)
      print(
        '[ReschedDebug][ERROR] refillScheduledFromPersistedPlans failed: $e',
      );
  }
}

class BillsTab extends StatefulWidget {
  final List<Map<String, dynamic>> rows;
  final void Function(List<Map<String, dynamic>> newRows) onRowsChanged;

  const BillsTab({super.key, required this.rows, required this.onRowsChanged});

  @override
  State<BillsTab> createState() => _BillsTabState();
}

/// Helper to reschedule all bills in a list at once.
/// Safe and idempotent: it cancels and recreates schedules per-bill.
Future<int> rescheduleAllBills(List<Map<String, dynamic>> rows) async {
  // Clear all pending local notifications to avoid leftovers from ID scheme changes
  try {
    await NotificationService().cancelAll();
  } catch (_) {}
  for (int i = 0; i < rows.length; i++) {
    try {
      await _BillsTabState._scheduleIfNeeded(i, rows[i]);
    } catch (_) {}
  }
  try {
    final pending = await NotificationService().pendingRequests();
    return pending.length;
  } catch (_) {
    return 0;
  }
}

class _BillsTabState extends State<BillsTab> {
  String _sort = 'Due (soonest)';
  bool _searchExpanded = false;
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final rows = widget.rows;
    final currency = NumberFormat.currency(symbol: '₱', decimalDigits: 2);
    // Build a stable index mapping sorted and filtered; display-only
    // We keep original indices for scheduling/cancel IDs
    bool matchesQuery(Map<String, dynamic> r) {
      final q = _query.trim().toLowerCase();
      if (q.isEmpty) return true;
      final name = (r['Name'] ?? '').toString().toLowerCase();
      final note = (r['Note'] ?? '').toString().toLowerCase();
      final due = (r['Due Date'] ?? '').toString().toLowerCase();
      final time = (r['Time'] ?? '').toString().toLowerCase();
      final repeat = (r['Repeat'] ?? '').toString().toLowerCase();
      final amt = ((r['Amount'] ?? 0) as num).toString();
      return name.contains(q) ||
          note.contains(q) ||
          due.contains(q) ||
          time.contains(q) ||
          repeat.contains(q) ||
          amt.contains(q);
    }

    int group(Map<String, dynamic> r) {
      final enabled = r['Enabled'] == true;
      final repeatStr = (r['Repeat'] ?? 'None').toString();
      final isOneTimePaid = !enabled && repeatStr == 'None';
      final dueStr = (r['Due Date'] ?? '') as String;
      final hasDue = dueStr.isNotEmpty && DateTime.tryParse(dueStr) != null;
      if (isOneTimePaid) return 2; // paid -> last
      if (!hasDue) return 1; // no due date -> near bottom
      return 0; // normal dated item
    }

    int diffDays(Map<String, dynamic> r) {
      final dueStr = (r['Due Date'] ?? '') as String;
      final dt = DateTime.tryParse(dueStr);
      if (dt == null) return 1 << 20; // effectively large
      final today = DateTime.now();
      final d0 = DateTime(today.year, today.month, today.day);
      final due0 = DateTime(dt.year, dt.month, dt.day);
      return due0.difference(d0).inDays; // negative => overdue
    }

    List<int> visibleSortedIndices() {
      final idx = <int>[];
      for (int i = 0; i < rows.length; i++) {
        if (matchesQuery(rows[i])) idx.add(i);
      }
      int byDueAsc(int a, int b) {
        final ra = rows[a];
        final rb = rows[b];
        final ga = group(ra);
        final gb = group(rb);
        if (ga != gb) return ga.compareTo(gb);
        if (ga == 0) {
          final da = diffDays(ra);
          final db = diffDays(rb);
          if (da != db) return da.compareTo(db);
        }
        final na = (ra['Name'] ?? '').toString().toLowerCase();
        final nb = (rb['Name'] ?? '').toString().toLowerCase();
        return na.compareTo(nb);
      }

      int byDueDesc(int a, int b) => byDueAsc(b, a);
      int byAmtHigh(int a, int b) => ((rows[b]['Amount'] ?? 0) as num)
          .compareTo((rows[a]['Amount'] ?? 0) as num);
      int byAmtLow(int a, int b) => -byAmtHigh(a, b);
      int byName(int a, int b) {
        final na = (rows[a]['Name'] ?? '').toString().toLowerCase();
        final nb = (rows[b]['Name'] ?? '').toString().toLowerCase();
        return na.compareTo(nb);
      }

      switch (_sort) {
        case 'Due (latest)':
          idx.sort(byDueDesc);
          break;
        case 'Amount (high → low)':
          idx.sort(byAmtHigh);
          break;
        case 'Amount (low → high)':
          idx.sort(byAmtLow);
          break;
        case 'Name (A→Z)':
          idx.sort(byName);
          break;
        case 'Due (soonest)':
        default:
          idx.sort(byDueAsc);
      }
      return idx;
    }

    final sortedIndices = visibleSortedIndices();
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: AppGradientBackground(
        child: Column(
          children: [
            // Header: search + sort controls
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 220),
                    transitionBuilder: (child, anim) => FadeTransition(
                      opacity: anim,
                      child: ScaleTransition(
                        scale: Tween<double>(
                          begin: 0.95,
                          end: 1.0,
                        ).animate(anim),
                        child: child,
                      ),
                    ),
                    child: _searchExpanded
                        ? Padding(
                            key: const ValueKey('bills-search-expanded'),
                            padding: const EdgeInsets.only(bottom: 8),
                            child: PressableNeumorphic(
                              borderRadius: 16,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 4,
                              ),
                              child: Row(
                                children: [
                                  const Icon(Icons.search, size: 18),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: TextField(
                                      controller: _searchCtrl,
                                      autofocus: true,
                                      decoration: const InputDecoration(
                                        hintText: 'Search bills…',
                                        border: InputBorder.none,
                                      ),
                                      onChanged: (v) =>
                                          setState(() => _query = v),
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: 'Clear',
                                    icon: const Icon(Icons.close, size: 20),
                                    onPressed: () {
                                      setState(() {
                                        _searchCtrl.clear();
                                        _query = '';
                                        _searchExpanded = false;
                                      });
                                    },
                                  ),
                                ],
                              ),
                            ),
                          )
                        : const SizedBox.shrink(
                            key: ValueKey('bills-search-collapsed'),
                          ),
                  ),
                  Align(
                    alignment: Alignment.centerRight,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        PressableNeumorphic(
                          borderRadius: 24,
                          padding: const EdgeInsets.all(8),
                          onTap: () => setState(() => _searchExpanded = true),
                          child: const Icon(Icons.search),
                        ),
                        const SizedBox(width: 8),
                        PopupMenuButton<String>(
                          tooltip: 'Sort',
                          onSelected: (v) => setState(() => _sort = v),
                          itemBuilder: (ctx) => const [
                            PopupMenuItem(
                              value: 'Due (soonest)',
                              child: Text('Due (soonest)'),
                            ),
                            PopupMenuItem(
                              value: 'Due (latest)',
                              child: Text('Due (latest)'),
                            ),
                            PopupMenuItem(
                              value: 'Amount (high → low)',
                              child: Text('Amount (high → low)'),
                            ),
                            PopupMenuItem(
                              value: 'Amount (low → high)',
                              child: Text('Amount (low → high)'),
                            ),
                            PopupMenuItem(
                              value: 'Name (A→Z)',
                              child: Text('Name (A→Z)'),
                            ),
                          ],
                          child: PressableNeumorphic(
                            borderRadius: 24,
                            padding: const EdgeInsets.all(8),
                            child: const Icon(Icons.filter_list),
                          ),
                        ),
                        const SizedBox(width: 8),
                        // Hide debug/test menu in release builds
                        if (kDebugMode)
                          PopupMenuButton<String>(
                            tooltip: 'More',
                            onSelected: (key) async {
                              switch (key) {
                                case 'resched-next':
                                  try {
                                    // ignore: avoid_print
                                    print(
                                      '[ReschedDebug] user set resched_all_bills_next_launch=true',
                                    );
                                    final box = Hive.box('budgetBox');
                                    // Use a global flag; main_tabs_page will also scope by account when reading
                                    await box.put(
                                      'resched_all_bills_next_launch',
                                      true,
                                    );
                                    // ignore: avoid_print
                                    print(
                                      '[ReschedDebug] resched_all_bills_next_launch persisted',
                                    );
                                    if (context.mounted) {
                                      ScaffoldMessenger.of(
                                        context,
                                      ).showSnackBar(
                                        const SnackBar(
                                          content: Text(
                                            'Will reschedule all bills on next app launch',
                                          ),
                                        ),
                                      );
                                    }
                                  } catch (_) {}
                                  break;
                                case 'resched-now-debug':
                                  // Run the reschedule in the background so the UI stays responsive.
                                  if (context.mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      const SnackBar(
                                        content: Text(
                                          'Reschedule started in background',
                                        ),
                                      ),
                                    );
                                  }
                                  // Debug trace of user action
                                  // ignore: avoid_print
                                  if (kDebugMode)
                                    print(
                                      '[ReschedDebug] user invoked resched-now-debug',
                                    );
                                  Future(() async {
                                    try {
                                      final box = Hive.box('budgetBox');
                                      // Compute planned schedule for all bills
                                      final List<Map<String, dynamic>> dump =
                                          [];
                                      for (int i = 0; i < rows.length; i++) {
                                        try {
                                          final planned =
                                              _BillsTabState._computePlannedSchedule(
                                                i,
                                                rows[i],
                                              );
                                          dump.addAll(planned);
                                        } catch (_) {}
                                      }
                                      // Print a concise summary to console for debugging
                                      // ignore: avoid_print
                                      if (kDebugMode)
                                        print(
                                          '[ReschedDebug] planned_total=${dump.length} entries',
                                        );
                                      // Print first few planned entries
                                      for (
                                        int i = 0;
                                        i < dump.length && i < 8;
                                        i++
                                      ) {
                                        final it = dump[i];
                                        // ignore: avoid_print
                                        if (kDebugMode)
                                          print(
                                            '[ReschedDebug] sample id=${it['id']} dt=${it['dt']} title=${(it['title'] ?? '').toString().replaceAll('\n', ' ')}',
                                          );
                                      }

                                      // Cancel all and schedule only future planned items
                                      await NotificationService().cancelAll();
                                      int scheduledCount = 0;
                                      final now = DateTime.now();

                                      // Safety: check how many pending notifications already exist
                                      // and only schedule up to the configured cap.
                                      try {
                                        final pending =
                                            await NotificationService()
                                                .pendingRequests();
                                        final int pendingCount = pending.length;
                                        int allowed =
                                            _kMaxConcurrentAlarms -
                                            pendingCount;
                                        // ignore: avoid_print
                                        if (kDebugMode)
                                          print(
                                            '[ReschedDebug] pending=$pendingCount allowed_to_schedule=$allowed planned_total=${dump.length}',
                                          );

                                        if (allowed <= 0) {
                                          // nothing to schedule; persist dump and return
                                          for (final item in dump) {
                                            item['scheduled'] = false;
                                          }
                                          await box.put(
                                            'reschedule_debug_dump',
                                            dump,
                                          );
                                          await box.put(
                                            'reschedule_debug_count',
                                            scheduledCount,
                                          );
                                          // ignore: avoid_print
                                          if (kDebugMode)
                                            print(
                                              '[ReschedDebug] reached max concurrent alarms; scheduling skipped',
                                            );
                                          if (context.mounted) {
                                            ScaffoldMessenger.of(
                                              context,
                                            ).showSnackBar(
                                              const SnackBar(
                                                content: Text(
                                                  'No available alarm slots to schedule notifications (cap reached)',
                                                ),
                                              ),
                                            );
                                          }
                                        } else {
                                          for (final item in dump) {
                                            if (allowed <= 0) {
                                              item['scheduled'] = false;
                                              continue;
                                            }
                                            final dt = DateTime.tryParse(
                                              item['dt'] ?? '',
                                            );
                                            // allow dt >= now (inclusive) for debug reschedule
                                            if (dt != null &&
                                                !dt.isBefore(now)) {
                                              final id = item['id'] as int;
                                              // Print each schedule attempt to console
                                              // ignore: avoid_print
                                              if (kDebugMode)
                                                print(
                                                  '[ReschedDebug] scheduling id=$id at $dt',
                                                );
                                              await NotificationService()
                                                  .schedule(
                                                    id,
                                                    title:
                                                        item['title'] as String,
                                                    body:
                                                        item['body'] as String,
                                                    firstDateTime: dt,
                                                    repeat:
                                                        RepeatIntervalMode.none,
                                                    payload:
                                                        item['payload']
                                                            as String?,
                                                  );
                                              scheduledCount++;
                                              allowed--;
                                              item['scheduled'] = true;
                                            } else {
                                              item['scheduled'] = false;
                                            }
                                          }
                                        }
                                      } catch (e) {
                                        // If pendingRequests failed for some reason, fall back to naive scheduling
                                        // ignore: avoid_print
                                        if (kDebugMode)
                                          print(
                                            '[ReschedDebug][ERROR] failed to read pendingRequests: $e — proceeding with scheduling but this may hit platform limits',
                                          );
                                        for (final item in dump) {
                                          final dt = DateTime.tryParse(
                                            item['dt'] ?? '',
                                          );
                                          if (dt != null && !dt.isBefore(now)) {
                                            final id = item['id'] as int;
                                            // ignore: avoid_print
                                            if (kDebugMode)
                                              print(
                                                '[ReschedDebug] scheduling id=$id at $dt (no pending info)',
                                              );
                                            await NotificationService()
                                                .schedule(
                                                  id,
                                                  title:
                                                      item['title'] as String,
                                                  body: item['body'] as String,
                                                  firstDateTime: dt,
                                                  repeat:
                                                      RepeatIntervalMode.none,
                                                  payload:
                                                      item['payload']
                                                          as String?,
                                                );
                                            scheduledCount++;
                                            item['scheduled'] = true;
                                          } else {
                                            item['scheduled'] = false;
                                          }
                                        }
                                      }
                                      await box.put(
                                        'reschedule_debug_dump',
                                        dump,
                                      );
                                      await box.put(
                                        'reschedule_debug_count',
                                        scheduledCount,
                                      );
                                      // Final summary print
                                      // ignore: avoid_print
                                      if (kDebugMode)
                                        print(
                                          '[ReschedDebug] scheduled_count=$scheduledCount dumpKey=reschedule_debug_dump',
                                        );
                                      if (context.mounted) {
                                        ScaffoldMessenger.of(
                                          context,
                                        ).showSnackBar(
                                          SnackBar(
                                            content: Text(
                                              'Rescheduled in background — $scheduledCount notifications scheduled; dump saved as reschedule_debug_dump',
                                            ),
                                          ),
                                        );
                                      }
                                    } catch (e) {
                                      // ignore: avoid_print
                                      print('[ReschedDebug][ERROR] $e');
                                      if (context.mounted) {
                                        ScaffoldMessenger.of(
                                          context,
                                        ).showSnackBar(
                                          SnackBar(
                                            content: Text(
                                              'Reschedule failed: $e',
                                            ),
                                          ),
                                        );
                                      }
                                    }
                                  });
                                  break;
                                case 'view-resched-dump':
                                  try {
                                    final box = Hive.box('budgetBox');
                                    final dump = box.get(
                                      'reschedule_debug_dump',
                                    );
                                    final count = box.get(
                                      'reschedule_debug_count',
                                    );
                                    if (!mounted) break;
                                    await showDialog<void>(
                                      context: context,
                                      builder: (d) {
                                        if (dump == null) {
                                          return AlertDialog(
                                            title: const Text(
                                              'Reschedule dump',
                                            ),
                                            content: const Text(
                                              'No reschedule dump found.',
                                            ),
                                            actions: [
                                              TextButton(
                                                onPressed: () =>
                                                    Navigator.of(d).pop(),
                                                child: const Text('Close'),
                                              ),
                                            ],
                                          );
                                        }
                                        final buf = StringBuffer();
                                        buf.writeln(
                                          'Scheduled count: ${count ?? 0}',
                                        );
                                        buf.writeln('---');
                                        try {
                                          final list = (dump is List)
                                              ? dump
                                              : jsonDecode(dump.toString());
                                          for (final e in list) {
                                            try {
                                              final id = e['id'];
                                              final dt = e['dt'];
                                              final title = (e['title'] ?? '')
                                                  .toString();
                                              buf.writeln(
                                                'id:$id @ $dt — ${title.length > 60 ? title.substring(0, 60) + '...' : title}',
                                              );
                                            } catch (_) {}
                                          }
                                        } catch (e) {
                                          buf.writeln(dump.toString());
                                        }
                                        return AlertDialog(
                                          title: const Text('Reschedule dump'),
                                          content: SizedBox(
                                            width: double.maxFinite,
                                            child: SingleChildScrollView(
                                              child: Text(buf.toString()),
                                            ),
                                          ),
                                          actions: [
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.of(d).pop(),
                                              child: const Text('Close'),
                                            ),
                                          ],
                                        );
                                      },
                                    );
                                  } catch (e) {
                                    if (mounted) {
                                      ScaffoldMessenger.of(
                                        context,
                                      ).showSnackBar(
                                        SnackBar(
                                          content: Text(
                                            'Failed to read dump: $e',
                                          ),
                                        ),
                                      );
                                    }
                                  }
                                  break;
                                case 'dump-to-file':
                                  try {
                                    if (context.mounted) {
                                      ScaffoldMessenger.of(
                                        context,
                                      ).showSnackBar(
                                        const SnackBar(
                                          content: Text(
                                            'Creating reschedule dump file...',
                                          ),
                                        ),
                                      );
                                    }
                                    // ignore: avoid_print
                                    if (kDebugMode)
                                      print(
                                        '[ReschedDebug] user invoked dump-to-file',
                                      );
                                    final path =
                                        await dumpRescheduleDebugToFile();
                                    if (path != null) {
                                      await Clipboard.setData(
                                        ClipboardData(text: path),
                                      );
                                      if (context.mounted) {
                                        ScaffoldMessenger.of(
                                          context,
                                        ).showSnackBar(
                                          SnackBar(
                                            content: Text(
                                              'Dump written: $path (path copied to clipboard)',
                                            ),
                                          ),
                                        );
                                      }
                                    } else {
                                      if (context.mounted) {
                                        ScaffoldMessenger.of(
                                          context,
                                        ).showSnackBar(
                                          const SnackBar(
                                            content: Text(
                                              'Failed to create dump file',
                                            ),
                                          ),
                                        );
                                      }
                                    }
                                  } catch (e) {
                                    // ignore: avoid_print
                                    if (kDebugMode)
                                      print(
                                        '[ReschedDebug][ERROR] dump-to-file failed: $e',
                                      );
                                    if (context.mounted) {
                                      ScaffoldMessenger.of(
                                        context,
                                      ).showSnackBar(
                                        SnackBar(
                                          content: Text(
                                            'Failed to create dump file: $e',
                                          ),
                                        ),
                                      );
                                    }
                                  }
                                  break;
                                case 'show-pending':
                                  try {
                                    final pending = await NotificationService()
                                        .pendingRequests();
                                    // debug: log pending size and sample ids
                                    try {
                                      final sampleIds = pending
                                          .take(8)
                                          .map((p) => p.id)
                                          .join(',');
                                      // ignore: avoid_print
                                      if (kDebugMode)
                                        print(
                                          '[ReschedDebug] show-pending got pending=${pending.length} sample_ids=$sampleIds',
                                        );
                                    } catch (_) {}
                                    if (!mounted) break;
                                    // Try to correlate timestamps from the last debug dump if available
                                    final box = Hive.box('budgetBox');
                                    final dumpRaw = box.get(
                                      'reschedule_debug_dump',
                                    );
                                    final Map<int, String> idToDt = {};
                                    try {
                                      final list = (dumpRaw is List)
                                          ? dumpRaw
                                          : (dumpRaw == null
                                                ? []
                                                : jsonDecode(
                                                    dumpRaw.toString(),
                                                  ));
                                      for (final e in list) {
                                        try {
                                          final id = e['id'];
                                          final dt = e['dt'];
                                          if (id is int && dt is String)
                                            idToDt[id] = dt;
                                        } catch (_) {}
                                      }
                                    } catch (_) {}

                                    await showDialog<void>(
                                      context: context,
                                      builder: (d) {
                                        final buf = StringBuffer();
                                        buf.writeln(
                                          'Pending notifications: ${pending.length}',
                                        );
                                        buf.writeln('---');
                                        for (final p in pending) {
                                          try {
                                            final raw = idToDt[p.id];
                                            String ts = 'n/a';
                                            try {
                                              if (raw != null) {
                                                final dt = DateTime.parse(
                                                  raw,
                                                ).toLocal();
                                                ts = DateFormat(
                                                  'yyyy-MM-dd HH:mm',
                                                ).format(dt);
                                              }
                                            } catch (_) {}
                                            buf.writeln(
                                              'id:${p.id} ts:$ts title:${p.title ?? ''} payload:${p.payload ?? ''}',
                                            );
                                          } catch (_) {}
                                        }
                                        return AlertDialog(
                                          title: const Text(
                                            'Pending notifications',
                                          ),
                                          content: SizedBox(
                                            width: double.maxFinite,
                                            child: SingleChildScrollView(
                                              child: Text(buf.toString()),
                                            ),
                                          ),
                                          actions: [
                                            TextButton(
                                              onPressed: () async {
                                                await Clipboard.setData(
                                                  ClipboardData(
                                                    text: buf.toString(),
                                                  ),
                                                );
                                                if (context.mounted) {
                                                  ScaffoldMessenger.of(
                                                    context,
                                                  ).showSnackBar(
                                                    const SnackBar(
                                                      content: Text(
                                                        'Pending list copied to clipboard',
                                                      ),
                                                    ),
                                                  );
                                                }
                                              },
                                              child: const Text('Copy'),
                                            ),
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.of(d).pop(),
                                              child: const Text('Close'),
                                            ),
                                          ],
                                        );
                                      },
                                    );
                                  } catch (e) {
                                    if (mounted) {
                                      ScaffoldMessenger.of(
                                        context,
                                      ).showSnackBar(
                                        SnackBar(
                                          content: Text(
                                            'Failed to read pending notifications: $e',
                                          ),
                                        ),
                                      );
                                    }
                                  }
                                  break;
                                case 'clear-pending':
                                  try {
                                    final confirm = await showDialog<bool>(
                                      context: context,
                                      builder: (d) => AlertDialog(
                                        title: const Text('Clear all pending'),
                                        content: const Text(
                                          'Cancel all scheduled notifications? This cannot be undone.',
                                        ),
                                        actions: [
                                          TextButton(
                                            onPressed: () =>
                                                Navigator.of(d).pop(false),
                                            child: const Text('No'),
                                          ),
                                          TextButton(
                                            onPressed: () =>
                                                Navigator.of(d).pop(true),
                                            child: const Text('Yes'),
                                          ),
                                        ],
                                      ),
                                    );
                                    if (confirm == true) {
                                      // ignore: avoid_print
                                      if (kDebugMode)
                                        print(
                                          '[ReschedDebug] clear-pending confirmed by user',
                                        );
                                      await NotificationService().cancelAll();
                                      // ignore: avoid_print
                                      if (kDebugMode)
                                        print(
                                          '[ReschedDebug] clear-pending cancelAll() returned',
                                        );
                                      if (context.mounted) {
                                        ScaffoldMessenger.of(
                                          context,
                                        ).showSnackBar(
                                          const SnackBar(
                                            content: Text(
                                              'All pending notifications cleared',
                                            ),
                                          ),
                                        );
                                      }
                                    }
                                  } catch (e) {
                                    if (mounted) {
                                      ScaffoldMessenger.of(
                                        context,
                                      ).showSnackBar(
                                        SnackBar(
                                          content: Text(
                                            'Failed to clear pending notifications: $e',
                                          ),
                                        ),
                                      );
                                    }
                                  }
                                  break;
                                case 'send-test-now':
                                  try {
                                    // Use a high, unlikely-to-collide id for tests
                                    const testId = 999999;
                                    // ignore: avoid_print
                                    if (kDebugMode)
                                      print(
                                        '[ReschedDebug] send-test-now invoked testId=$testId',
                                      );
                                    await NotificationService().showNow(
                                      testId,
                                      title: 'BudgetBuddy test',
                                      body:
                                          'This is a test notification. If you don\'t see it, check device notification settings and battery optimizations.',
                                    );
                                    if (context.mounted) {
                                      ScaffoldMessenger.of(
                                        context,
                                      ).showSnackBar(
                                        const SnackBar(
                                          content: Text(
                                            'Test notification sent',
                                          ),
                                        ),
                                      );
                                    }
                                  } catch (e) {
                                    if (context.mounted) {
                                      ScaffoldMessenger.of(
                                        context,
                                      ).showSnackBar(
                                        SnackBar(
                                          content: Text(
                                            'Failed to send test notification: $e',
                                          ),
                                        ),
                                      );
                                    }
                                  }
                                  break;
                              }
                            },
                            itemBuilder: (ctx) => const [
                              PopupMenuItem(
                                value: 'resched-next',
                                child: Text('Reschedule all on next launch'),
                              ),
                              PopupMenuItem(
                                value: 'resched-now-debug',
                                child: Text('Reschedule now (debug)'),
                              ),
                              PopupMenuItem(
                                value: 'dump-to-file',
                                child: Text('Dump schedule to file'),
                              ),
                              PopupMenuItem(
                                value: 'show-pending',
                                child: Text('Show pending notifications'),
                              ),
                              PopupMenuItem(
                                value: 'clear-pending',
                                child: Text('Clear all pending notifications'),
                              ),
                              PopupMenuItem(
                                value: 'send-test-now',
                                child: Text('Send test now'),
                              ),
                            ],
                            child: PressableNeumorphic(
                              borderRadius: 24,
                              padding: const EdgeInsets.all(8),
                              child: const Icon(Icons.more_vert),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: sortedIndices.isEmpty
                  ? const Center(child: Text("No bills yet. Tap '+' to add."))
                  : ListView.builder(
                      padding: const EdgeInsets.only(bottom: 96),
                      itemCount: sortedIndices.length,
                      itemBuilder: (context, index) {
                        final origIndex = sortedIndices[index];
                        final bill = rows[origIndex];
                        final enabled = bill['Enabled'] == true;
                        final repeatStr = (bill['Repeat'] ?? 'None') as String;
                        final bool isOneTimePaid =
                            !enabled && repeatStr == 'None';
                        // Compute days-left info based on Due Date (yyyy-MM-dd)
                        final String dueDateStr =
                            (bill['Due Date'] ?? '') as String;
                        String daysInfo = '';
                        if (dueDateStr.isNotEmpty) {
                          final dt = DateTime.tryParse(dueDateStr);
                          if (dt != null) {
                            final today = DateTime.now();
                            final d0 = DateTime(
                              today.year,
                              today.month,
                              today.day,
                            );
                            final due0 = DateTime(dt.year, dt.month, dt.day);
                            final diff = due0.difference(d0).inDays;
                            if (diff > 1) {
                              daysInfo = 'Due in $diff days';
                            } else if (diff == 1) {
                              daysInfo = 'Due tomorrow';
                            } else if (diff == 0) {
                              daysInfo = 'Due today';
                            } else {
                              daysInfo =
                                  'Overdue by ${-diff} day${diff == -1 ? '' : 's'}';
                            }
                          }
                        }
                        return Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                          child: PressableNeumorphic(
                            borderRadius: 16,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 6,
                            ),
                            child: ListTile(
                              visualDensity: const VisualDensity(
                                horizontal: -2,
                                vertical: -2,
                              ),
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              leading: Icon(
                                Icons.receipt_long_outlined,
                                color: enabled
                                    ? Theme.of(context).colorScheme.primary
                                    : Colors.grey,
                              ),
                              title: Text(bill['Name'] ?? 'Untitled'),
                              subtitle: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    "${currency.format((bill['Amount'] ?? 0) as num)}  •  ${bill['Due Date'] ?? ''}  ${bill['Time'] ?? ''}",
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  if (isOneTimePaid) ...[
                                    const SizedBox(height: 2),
                                    Text(
                                      'Paid',
                                      style: TextStyle(
                                        color: Colors.green[700],
                                        fontSize: 12,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ] else if (daysInfo.isNotEmpty) ...[
                                    const SizedBox(height: 2),
                                    Text(
                                      daysInfo,
                                      style: TextStyle(
                                        color: daysInfo.startsWith('Overdue')
                                            ? Colors.red
                                            : (daysInfo == 'Due today'
                                                  ? Colors.orange
                                                  : Colors.grey[700]),
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                              trailing: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Transform.scale(
                                      scale: 0.85,
                                      child: Switch(
                                        value: enabled,
                                        onChanged: (v) async {
                                          // ignore: avoid_print
                                          print(
                                            '[ReschedDebug] toggle index=$origIndex enabled=$v',
                                          );
                                          final updated =
                                              Map<String, dynamic>.from(bill);
                                          updated['Enabled'] = v;
                                          final newRows =
                                              List<Map<String, dynamic>>.from(
                                                rows,
                                              );
                                          newRows[origIndex] = updated;
                                          widget.onRowsChanged(newRows);
                                          // Schedule in background so UI isn't blocked
                                          _BillsTabState._scheduleIfNeeded(
                                            origIndex,
                                            updated,
                                          );
                                        },
                                      ),
                                    ),
                                    if (!isOneTimePaid) ...[
                                      IconButton(
                                        iconSize: 20,
                                        padding: EdgeInsets.zero,
                                        constraints:
                                            const BoxConstraints.tightFor(
                                              width: 32,
                                              height: 32,
                                            ),
                                        tooltip: 'Mark as paid',
                                        icon: Icon(
                                          Icons.autorenew,
                                          color: Theme.of(
                                            context,
                                          ).colorScheme.tertiary,
                                        ),
                                        onPressed: () async {
                                          final updated =
                                              Map<String, dynamic>.from(bill);
                                          final repeat =
                                              (updated['Repeat'] ?? 'None')
                                                  .toString()
                                                  .toLowerCase();
                                          if (repeat == 'none') {
                                            // One-time: disable reminders and mark as paid
                                            // ignore: avoid_print
                                            print(
                                              '[ReschedDebug] mark as paid (one-time) index=$origIndex',
                                            );
                                            updated['Enabled'] = false;
                                            final newRows =
                                                List<Map<String, dynamic>>.from(
                                                  rows,
                                                );
                                            newRows[origIndex] = updated;
                                            widget.onRowsChanged(newRows);
                                            // Schedule in background so UI isn't blocked
                                            _BillsTabState._scheduleIfNeeded(
                                              origIndex,
                                              updated,
                                            );
                                          } else {
                                            // Recurring: advance Due Date to the next cycle after today
                                            final currentDueStr =
                                                (updated['Due Date'] ?? '')
                                                    as String;
                                            final currentDue =
                                                currentDueStr.isEmpty
                                                ? null
                                                : DateTime.tryParse(
                                                    currentDueStr,
                                                  );
                                            if (currentDue != null) {
                                              final nextDate =
                                                  _nextOccurrenceDateOnly(
                                                    currentDue,
                                                    repeat,
                                                  );
                                              updated['Due Date'] = _fmtYMD(
                                                nextDate,
                                              );
                                              final newRows =
                                                  List<
                                                    Map<String, dynamic>
                                                  >.from(rows);
                                              newRows[origIndex] = updated;
                                              widget.onRowsChanged(newRows);
                                              // ignore: avoid_print
                                              print(
                                                '[ReschedDebug] mark as paid (recurring) advanced index=$origIndex next=$nextDate',
                                              );
                                              // Schedule in background so UI isn't blocked
                                              _BillsTabState._scheduleIfNeeded(
                                                origIndex,
                                                updated,
                                              );
                                            }
                                          }
                                        },
                                      ),
                                    ],
                                    // Edit icon removed (tap the row to edit)
                                    IconButton(
                                      iconSize: 20,
                                      padding: EdgeInsets.zero,
                                      constraints:
                                          const BoxConstraints.tightFor(
                                            width: 32,
                                            height: 32,
                                          ),
                                      icon: const Icon(
                                        Icons.delete,
                                        color: Colors.redAccent,
                                      ),
                                      onPressed: () async {
                                        final confirm = await showDialog<bool>(
                                          context: context,
                                          builder: (d) => AlertDialog(
                                            title: const Text('Delete Bill'),
                                            content: const Text(
                                              'Delete this bill and its reminder?',
                                            ),
                                            actions: [
                                              TextButton(
                                                onPressed: () =>
                                                    Navigator.of(d).pop(false),
                                                child: const Text('Cancel'),
                                              ),
                                              TextButton(
                                                onPressed: () =>
                                                    Navigator.of(d).pop(true),
                                                child: const Text('Delete'),
                                              ),
                                            ],
                                          ),
                                        );
                                        if (confirm == true) {
                                          // Log deletion request and index
                                          // ignore: avoid_print
                                          print(
                                            '[ReschedDebug] delete bill at index=$origIndex requested',
                                          );
                                          final newRows =
                                              List<Map<String, dynamic>>.from(
                                                rows,
                                              );
                                          newRows.removeAt(origIndex);
                                          widget.onRowsChanged(newRows);
                                          // Cancel the entire notification series for this bill
                                          // ignore: avoid_print
                                          print(
                                            '[ReschedDebug] delete: cancelling series for index=$origIndex',
                                          );
                                          for (final id in _seriesIds(
                                            origIndex,
                                          )) {
                                            await NotificationService().cancel(
                                              id,
                                            );
                                          }
                                        }
                                      },
                                    ),
                                  ],
                                ),
                              ),
                              onTap: () async {
                                final edited =
                                    await Navigator.push<Map<String, dynamic>>(
                                      context,
                                      MaterialPageRoute(
                                        builder: (_) =>
                                            _BillEditPage(initial: bill),
                                      ),
                                    );
                                if (edited != null) {
                                  final merged = {
                                    ...bill,
                                    ...edited,
                                    if (bill['id'] != null) 'id': bill['id'],
                                  };
                                  final newRows =
                                      List<Map<String, dynamic>>.from(rows);
                                  newRows[origIndex] = merged;
                                  widget.onRowsChanged(newRows);
                                  // Schedule in background so UI isn't blocked
                                  _BillsTabState._scheduleIfNeeded(
                                    origIndex,
                                    merged,
                                  );
                                }
                              },
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        heroTag: 'bills-fab',
        icon: const Icon(Icons.add_alert),
        label: const Text('Add Bill Reminder'),
        onPressed: () async {
          final created = await Navigator.push<Map<String, dynamic>>(
            context,
            MaterialPageRoute(builder: (_) => const _BillEditPage()),
          );
          if (created != null) {
            final newRows = List<Map<String, dynamic>>.from(rows)..add(created);
            widget.onRowsChanged(newRows);
            // Schedule in background so UI isn't blocked
            _BillsTabState._scheduleIfNeeded(newRows.length - 1, created);
          }
        },
      ),
    );
  }

  // Reserve a large ID range per bill to support multiple reminders per day
  static int _notifIdFromIndex(int index) => 5000 + index * 1000;

  static Iterable<int> _seriesIds(int index) sync* {
    final base = _notifIdFromIndex(index);
    // New scheme: cancel a wide range reserved per bill
    for (int i = 0; i < 1000; i++) {
      yield base + i;
    }
    // Back-compat: also cancel the older narrow range that used 5000+index+offset
    final oldBase = 5000 + index;
    for (int i = 0; i < 20; i++) {
      yield oldBase + i;
    }
  }

  static Future<void> _scheduleIfNeeded(
    int index,
    Map<String, dynamic> bill,
  ) async {
    final enabled = bill['Enabled'] == true;
    if (!enabled) {
      // Cancel any pending reminders for this bill
      for (final id in _seriesIds(index)) {
        await NotificationService().cancel(id);
      }
      return;
    }

    final name = (bill['Name'] ?? 'Bill') as String;
    final billId = (bill['id'] ?? '').toString();
    final amount = bill['Amount'] is num
        ? (bill['Amount'] as num).toDouble()
        : 0.0;
    final dateStr = (bill['Due Date'] ?? '') as String; // yyyy-MM-dd
    final timeStrRaw = (bill['Time'] ?? '') as String; // may be blank
    final timeStr = timeStrRaw.trim().isEmpty ? '09:00' : timeStrRaw; // HH:mm
    final repeatStr = (bill['Repeat'] ?? 'None') as String;
    final repeat = _parseRepeat(repeatStr);

    if (dateStr.isEmpty) return;
    final parts = dateStr.split('-');
    if (parts.length != 3) return;
    final year = int.tryParse(parts[0]) ?? DateTime.now().year;
    final month = int.tryParse(parts[1]) ?? DateTime.now().month;
    final day = int.tryParse(parts[2]) ?? DateTime.now().day;
    final hm = timeStr.split(':');
    final hour = (hm.isNotEmpty ? int.tryParse(hm[0]) : null) ?? 9;
    final minute = (hm.length > 1 ? int.tryParse(hm[1]) : null) ?? 0;

    final due = DateTime(year, month, day, hour, minute);

    // Cancel any previous series before rescheduling
    for (final id in _seriesIds(index)) {
      await NotificationService().cancel(id);
    }

    // Safety: check how many pending notifications already exist and limit scheduling
    // to avoid triggering the Android per-UID alarm cap.
    int _remainingSlots = _kMaxConcurrentAlarms;
    try {
      final pending = await NotificationService().pendingRequests();
      _remainingSlots = _kMaxConcurrentAlarms - pending.length;
      // ignore: avoid_print
      print(
        '[ReschedDebug] per-bill check pending=${pending.length} remainingSlots=$_remainingSlots for index=$index',
      );
      if (_remainingSlots <= 0) {
        // Nothing to schedule now — bail out safely.
        // ignore: avoid_print
        print(
          '[ReschedDebug] no remaining alarm slots; skipping scheduling for bill index=$index',
        );
        return;
      }
    } catch (e) {
      // ignore: avoid_print
      print(
        '[ReschedDebug][ERROR] failed to query pendingRequests: $e — proceeding but may hit platform limits',
      );
    }

    // Schedule daily countdown notifications within last N days before due
    // Reduced from 7 to 3 days per user request.
    final now = DateTime.now();
    final startWindow = due.subtract(const Duration(days: _kSlidingWindowDays));
    final start = now.isAfter(startWindow)
        ? DateTime(now.year, now.month, now.day, hour, minute)
        : DateTime(
            startWindow.year,
            startWindow.month,
            startWindow.day,
            hour,
            minute,
          );

    // Configurable notifications per day at fixed local times to avoid crossing midnight.
    // Use daytime slots compatible with PH time. Adjust here if you prefer different windows.
    // Use a single daily slot (once per day) to reduce scheduled alarms.
    const allSlots = <int>[9]; // hours in local time (morning)
    final remindersPerDay = (bill['RemindersPerDay'] is num)
        ? (bill['RemindersPerDay'] as num).clamp(0, 1).toInt()
        : 1; // default to 1 per day
    final dailySlots = allSlots.take(remindersPerDay).toList();
    final base = _notifIdFromIndex(index);
    int dayIndex = 0;
    final leftovers = <Map<String, dynamic>>[];
    for (
      DateTime d = start;
      !d.isAfter(due);
      d = d.add(const Duration(days: 1))
    ) {
      final daysLeft = DateTime(
        due.year,
        due.month,
        due.day,
      ).difference(DateTime(d.year, d.month, d.day)).inDays;
      String whenLabel;
      if (daysLeft > 1) {
        whenLabel = '$daysLeft days left';
      } else if (daysLeft == 1) {
        whenLabel = 'Tomorrow';
      } else {
        whenLabel = 'Today';
      }
      final title = 'Bill due: $name';
      final body =
          '${NumberFormat.currency(symbol: '₱', decimalDigits: 2).format(amount)} • $whenLabel • due $dateStr $timeStr';

      for (int slot = 0; slot < dailySlots.length; slot++) {
        final slotHour = dailySlots[slot];
        // Align minutes to 0 so the reminders are predictable within the hour.
        final dt = DateTime(d.year, d.month, d.day, slotHour, 0);
        if (dt.isAfter(now)) {
          if (_remainingSlots <= 0) {
            // ignore: avoid_print
            print(
              '[ReschedDebug] reached cap while scheduling daily window for index=$index — deferring entry',
            );
            leftovers.add({
              'id': base + (dayIndex * dailySlots.length) + slot,
              'title': title,
              'body': body,
              'dt': dt.toIso8601String(),
              'payload': billId.isNotEmpty ? 'bill:$billId' : 'bill:$name',
            });
            continue;
          }
          final id = base + (dayIndex * dailySlots.length) + slot;
          await NotificationService().schedule(
            id,
            title: title,
            body: body,
            firstDateTime: dt,
            repeat: RepeatIntervalMode.none,
            payload: billId.isNotEmpty ? 'bill:$billId' : 'bill:$name',
          );
          _remainingSlots--;
        } else {
          // Past date: skip
        }
      }
      dayIndex++;
    }

    // Overdue window: schedule the same number of reminders per day for
    // `_kSlidingWindowDays` after due (reduced from 7 days).
    final overdueStart = DateTime(
      due.year,
      due.month,
      due.day,
    ).add(const Duration(days: 1));
    final overdueEnd = DateTime(
      due.year,
      due.month,
      due.day,
    ).add(const Duration(days: _kSlidingWindowDays));
    final overdueBegin = now.isAfter(overdueStart)
        ? DateTime(now.year, now.month, now.day, 0, 0)
        : overdueStart;
    int overdueIndex = 0;
    for (
      DateTime d = overdueBegin;
      !d.isAfter(overdueEnd);
      d = d.add(const Duration(days: 1))
    ) {
      final daysOver = DateTime(
        d.year,
        d.month,
        d.day,
      ).difference(DateTime(due.year, due.month, due.day)).inDays;
      final title = 'Overdue: $name';
      final body =
          '${NumberFormat.currency(symbol: '₱', decimalDigits: 2).format(amount)} • $daysOver day${daysOver == 1 ? '' : 's'} overdue • due $dateStr $timeStr';
      for (int slot = 0; slot < dailySlots.length; slot++) {
        final slotHour = dailySlots[slot];
        final dt = DateTime(d.year, d.month, d.day, slotHour, 0);
        if (dt.isAfter(now)) {
          if (_remainingSlots <= 0) {
            // ignore: avoid_print
            print(
              '[ReschedDebug] reached cap while scheduling overdue window for index=$index — deferring entry',
            );
            leftovers.add({
              'id': base + 600 + (overdueIndex * dailySlots.length) + slot,
              'title': title,
              'body': body,
              'dt': dt.toIso8601String(),
              'payload': billId.isNotEmpty ? 'bill:$billId' : 'bill:$name',
            });
            continue;
          }
          final id = base + 600 + (overdueIndex * dailySlots.length) + slot;
          await NotificationService().schedule(
            id,
            title: title,
            body: body,
            firstDateTime: dt,
            repeat: RepeatIntervalMode.none,
            payload: billId.isNotEmpty ? 'bill:$billId' : 'bill:$name',
          );
          _remainingSlots--;
        } else {
          // Past date: skip
        }
      }
      overdueIndex++;
    }

    // Also schedule the main due-time notification with optional repeat rule.
    // Clamp to non-sleep hours (morning/afternoon/early night) to avoid late-night pushes.
    const earliestHour = 9; // 9 AM
    const latestHour = 21; // 9 PM
    DateTime dueClamped;
    if (due.hour < earliestHour) {
      dueClamped = DateTime(due.year, due.month, due.day, earliestHour, 0);
    } else if (due.hour > latestHour) {
      dueClamped = DateTime(due.year, due.month, due.day, latestHour, 0);
    } else {
      // keep the due minute if within allowed window
      dueClamped = DateTime(due.year, due.month, due.day, due.hour, due.minute);
    }

    final finalTitle = 'Bill due: $name';
    final finalBody =
        '${NumberFormat.currency(symbol: '₱', decimalDigits: 2).format(amount)} due on $dateStr at $timeStr';
    // Use a stable high slot within the reserved range for the final due-time reminder
    // If daily reminders are disabled (0), schedule a single due-time notification.
    // If > 0, we've already scheduled same-day reminders in the daily loop and
    // avoid an extra to keep the count consistent.
    if (dailySlots.isEmpty) {
      if (_remainingSlots > 0) {
        await NotificationService().schedule(
          _notifIdFromIndex(index) + 999,
          title: finalTitle,
          body: finalBody,
          firstDateTime: dueClamped,
          repeat: repeat,
          payload: billId.isNotEmpty ? 'bill:$billId' : 'bill:$name',
        );
        _remainingSlots--;
      } else {
        leftovers.add({
          'id': _notifIdFromIndex(index) + 999,
          'title': finalTitle,
          'body': finalBody,
          'dt': dueClamped.toIso8601String(),
          'payload': billId.isNotEmpty ? 'bill:$billId' : 'bill:$name',
        });
      }
    }

    // Persist any leftover planned entries so they can be scheduled later by the refill helper
    try {
      final box = await Hive.openBox('budgetBox');
      final key = 'reschedule_future_plan_$index';
      if (leftovers.isEmpty) {
        await box.delete(key);
        // ignore: avoid_print
        print('[ReschedDebug] no leftovers for index=$index; cleared $key');
      } else {
        await box.put(key, leftovers);
        // ignore: avoid_print
        print('[ReschedDebug] persisted ${leftovers.length} leftovers to $key');
      }
    } catch (e) {
      // ignore: avoid_print
      print(
        '[ReschedDebug][ERROR] failed to persist leftovers for index=$index: $e',
      );
    }
  }

  /// Compute planned schedule entries for a bill without scheduling them.
  /// Returns a list of maps with keys: id, title, body, dt (ISO), payload
  static List<Map<String, dynamic>> _computePlannedSchedule(
    int index,
    Map<String, dynamic> bill,
  ) {
    final entries = <Map<String, dynamic>>[];
    final enabled = bill['Enabled'] == true;
    if (!enabled) return entries;

    final name = (bill['Name'] ?? 'Bill') as String;
    final billId = (bill['id'] ?? '').toString();
    final amount = bill['Amount'] is num
        ? (bill['Amount'] as num).toDouble()
        : 0.0;
    final dateStr = (bill['Due Date'] ?? '') as String; // yyyy-MM-dd
    final timeStrRaw = (bill['Time'] ?? '') as String; // may be blank
    final timeStr = timeStrRaw.trim().isEmpty ? '09:00' : timeStrRaw; // HH:mm

    if (dateStr.isEmpty) return entries;
    final parts = dateStr.split('-');
    if (parts.length != 3) return entries;
    final year = int.tryParse(parts[0]) ?? DateTime.now().year;
    final month = int.tryParse(parts[1]) ?? DateTime.now().month;
    final day = int.tryParse(parts[2]) ?? DateTime.now().day;
    final hm = timeStr.split(':');
    final hour = (hm.isNotEmpty ? int.tryParse(hm[0]) : null) ?? 9;
    final minute = (hm.length > 1 ? int.tryParse(hm[1]) : null) ?? 0;

    final due = DateTime(year, month, day, hour, minute);

    // Use same slots and RemindersPerDay logic as _scheduleIfNeeded
    const allSlots = <int>[9];
    final remindersPerDay = (bill['RemindersPerDay'] is num)
        ? (bill['RemindersPerDay'] as num).clamp(0, 1).toInt()
        : 1;
    final dailySlots = allSlots.take(remindersPerDay).toList();
    final base = _notifIdFromIndex(index);

    final startWindow = due.subtract(const Duration(days: _kSlidingWindowDays));
    final now = DateTime.now();
    final start = now.isAfter(startWindow)
        ? DateTime(now.year, now.month, now.day, hour, minute)
        : DateTime(
            startWindow.year,
            startWindow.month,
            startWindow.day,
            hour,
            minute,
          );

    int dayIndex = 0;
    for (
      DateTime d = start;
      !d.isAfter(due);
      d = d.add(const Duration(days: 1))
    ) {
      final daysLeft = DateTime(
        due.year,
        due.month,
        due.day,
      ).difference(DateTime(d.year, d.month, d.day)).inDays;
      String whenLabel;
      if (daysLeft > 1) {
        whenLabel = '$daysLeft days left';
      } else if (daysLeft == 1) {
        whenLabel = 'Tomorrow';
      } else {
        whenLabel = 'Today';
      }
      final title = 'Bill due: $name';
      final body =
          '${NumberFormat.currency(symbol: '₱', decimalDigits: 2).format(amount)} • $whenLabel • due $dateStr $timeStr';
      for (int slot = 0; slot < dailySlots.length; slot++) {
        final slotHour = dailySlots[slot];
        final dt = DateTime(d.year, d.month, d.day, slotHour, 0);
        final id = base + (dayIndex * dailySlots.length) + slot;
        entries.add({
          'id': id,
          'title': title,
          'body': body,
          'dt': dt.toIso8601String(),
          'payload': billId.isNotEmpty ? 'bill:$billId' : 'bill:$name',
        });
      }
      dayIndex++;
    }

    // overdue window
    final overdueStart = DateTime(
      due.year,
      due.month,
      due.day,
    ).add(const Duration(days: 1));
    final overdueEnd = DateTime(
      due.year,
      due.month,
      due.day,
    ).add(const Duration(days: _kSlidingWindowDays));
    int overdueIndex = 0;
    for (
      DateTime d = overdueStart;
      !d.isAfter(overdueEnd);
      d = d.add(const Duration(days: 1))
    ) {
      final daysOver = DateTime(
        d.year,
        d.month,
        d.day,
      ).difference(DateTime(due.year, due.month, due.day)).inDays;
      final title = 'Overdue: $name';
      final body =
          '${NumberFormat.currency(symbol: '₱', decimalDigits: 2).format(amount)} • $daysOver day${daysOver == 1 ? '' : 's'} overdue • due $dateStr $timeStr';
      for (int slot = 0; slot < dailySlots.length; slot++) {
        final slotHour = dailySlots[slot];
        final dt = DateTime(d.year, d.month, d.day, slotHour, 0);
        final id = base + 600 + (overdueIndex * dailySlots.length) + slot;
        entries.add({
          'id': id,
          'title': title,
          'body': body,
          'dt': dt.toIso8601String(),
          'payload': billId.isNotEmpty ? 'bill:$billId' : 'bill:$name',
        });
      }
      overdueIndex++;
    }

    // final due-time if dailySlots empty
    if (dailySlots.isEmpty) {
      final dueClamped = DateTime(
        due.year,
        due.month,
        due.day,
        due.hour.clamp(9, 21),
        0,
      );
      entries.add({
        'id': _notifIdFromIndex(index) + 999,
        'title': 'Bill due: $name',
        'body':
            '${NumberFormat.currency(symbol: '₱', decimalDigits: 2).format(amount)} due on $dateStr at $timeStr',
        'dt': dueClamped.toIso8601String(),
        'payload': billId.isNotEmpty ? 'bill:$billId' : 'bill:$name',
      });
    }

    return entries;
  }

  static RepeatIntervalMode _parseRepeat(String s) {
    switch (s.toLowerCase()) {
      case 'weekly':
        return RepeatIntervalMode.weekly;
      case 'monthly':
        return RepeatIntervalMode.monthly;
      case 'yearly':
        return RepeatIntervalMode.yearly;
      default:
        return RepeatIntervalMode.none;
    }
  }

  // Helpers to compute the next occurrence date (date-only) strictly after today
  static DateTime _today0() {
    final t = DateTime.now();
    return DateTime(t.year, t.month, t.day);
  }

  static DateTime _nextOccurrenceDateOnly(DateTime due, String repeat) {
    final today = _today0();
    DateTime d = DateTime(due.year, due.month, due.day);
    switch (repeat) {
      case 'weekly':
        while (!d.isAfter(today)) {
          d = d.add(const Duration(days: 7));
        }
        return d;
      case 'monthly':
        while (!d.isAfter(today)) {
          d = _addMonthsClamped(d, 1);
        }
        return d;
      case 'yearly':
        while (!d.isAfter(today)) {
          d = _addYearsClamped(d, 1);
        }
        return d;
      default:
        return d; // none - shouldn't be called in that case
    }
  }

  static DateTime _addMonthsClamped(DateTime d, int months) {
    int y = d.year;
    int m = d.month + months;
    while (m > 12) {
      y++;
      m -= 12;
    }
    while (m < 1) {
      y--;
      m += 12;
    }
    final lastDay = DateTime(y, m + 1, 0).day;
    final day = d.day <= lastDay ? d.day : lastDay;
    return DateTime(y, m, day);
  }

  static DateTime _addYearsClamped(DateTime d, int years) {
    final y = d.year + years;
    final m = d.month;
    final lastDay = DateTime(y, m + 1, 0).day;
    final day = d.day <= lastDay ? d.day : lastDay;
    return DateTime(y, m, day);
  }

  static String _fmtYMD(DateTime d) =>
      "${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}";
}

class _BillEditPage extends StatefulWidget {
  final Map<String, dynamic>? initial;
  const _BillEditPage({this.initial});

  @override
  State<_BillEditPage> createState() => _BillEditPageState();
}

class _BillEditPageState extends State<_BillEditPage> {
  late TextEditingController _name;
  late TextEditingController _amount;
  late TextEditingController _date; // yyyy-MM-dd
  late TextEditingController _time; // HH:mm
  late TextEditingController _note;
  String _repeat = 'None';
  bool _enabled = true;
  int _remindersPerDay = 1; // default 1 per day

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _name = TextEditingController(text: widget.initial?['Name'] ?? '');
    _amount = TextEditingController(
      text: widget.initial?['Amount'] is num
          ? (widget.initial!['Amount'] as num).toString()
          : '',
    );
    _date = TextEditingController(
      text:
          widget.initial?['Due Date'] ??
          "${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}",
    );
    _time = TextEditingController(text: widget.initial?['Time'] ?? '');
    _repeat = widget.initial?['Repeat'] ?? 'None';
    _enabled = widget.initial?['Enabled'] ?? true;
    _note = TextEditingController(text: widget.initial?['Note'] ?? '');
    _remindersPerDay = (widget.initial?['RemindersPerDay'] is num)
        ? (widget.initial!['RemindersPerDay'] as num).clamp(0, 1).toInt()
        : 1;
  }

  @override
  void dispose() {
    _name.dispose();
    _amount.dispose();
    _date.dispose();
    _time.dispose();
    _note.dispose();
    super.dispose();
  }

  bool get _canSave {
    final amt = double.tryParse(_amount.text.replaceAll(',', '')) ?? 0.0;
    // Only require name and amount
    return _name.text.trim().isNotEmpty && amt > 0;
  }

  Future<void> _pickDate() async {
    final init = DateTime.tryParse(_date.text) ?? DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: init,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (picked != null) {
      setState(() {
        _date.text =
            "${picked.year}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}";
      });
    }
  }

  Future<void> _pickTime() async {
    final parts = _time.text.split(':');
    final hourStr = parts.isNotEmpty ? parts[0] : '9';
    final minuteStr = parts.length > 1 ? parts[1] : '0';
    final init = TimeOfDay(
      hour: int.tryParse(hourStr) ?? 9,
      minute: int.tryParse(minuteStr) ?? 0,
    );
    final picked = await showTimePicker(context: context, initialTime: init);
    if (picked != null) {
      setState(() {
        _time.text =
            "${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}";
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AppGradientBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        extendBodyBehindAppBar: true,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          elevation: 0,
          scrolledUnderElevation: 0,
          surfaceTintColor: Colors.transparent,
          flexibleSpace: ClipRect(
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
              child: Container(
                color: Theme.of(
                  context,
                ).colorScheme.surface.withValues(alpha: 0.06),
              ),
            ),
          ),
          title: Text(widget.initial == null ? 'Add Bill' : 'Edit Bill'),
          actions: [
            IconButton(
              icon: Icon(
                Icons.save,
                color: _canSave ? Theme.of(context).colorScheme.primary : null,
              ),
              tooltip: _canSave ? 'Save' : 'Fill required fields',
              onPressed: _canSave
                  ? () {
                      final data = <String, dynamic>{
                        'Name': _name.text.trim(),
                        'Amount':
                            double.tryParse(_amount.text.replaceAll(',', '')) ??
                            0.0,
                        'Due Date': _date.text,
                        'Time': _time.text,
                        'Repeat': _repeat,
                        'Enabled': _enabled,
                        'Note': _note.text.trim(),
                        'RemindersPerDay': _remindersPerDay,
                        if (widget.initial?['id'] != null)
                          'id': widget.initial!['id'],
                      };
                      Navigator.pop(context, data);
                    }
                  : null,
            ),
          ],
        ),
        body: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            16,
            MediaQuery.of(context).padding.top + kToolbarHeight + 8,
            16,
            16,
          ),
          child: PressableNeumorphic(
            borderRadius: 16,
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                TextField(
                  controller: _name,
                  decoration: const InputDecoration(
                    labelText: 'Bill name',
                    prefixIcon: Icon(Icons.badge_outlined),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _amount,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(
                    labelText: 'Amount',
                    prefixIcon: Icon(Icons.payments_outlined),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _note,
                  maxLines: 2,
                  decoration: const InputDecoration(
                    labelText: 'Note (optional)',
                    prefixIcon: Icon(Icons.note_alt_outlined),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _date,
                        readOnly: true,
                        onTap: _pickDate,
                        decoration: const InputDecoration(
                          labelText: 'Due date',
                          prefixIcon: Icon(Icons.event_outlined),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        controller: _time,
                        readOnly: true,
                        onTap: _pickTime,
                        decoration: const InputDecoration(
                          labelText: 'Time',
                          prefixIcon: Icon(Icons.access_time),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: DropdownButtonFormField<String>(
                        initialValue: _repeat,
                        decoration: const InputDecoration(
                          labelText: 'Repeat',
                          prefixIcon: Icon(Icons.repeat),
                        ),
                        items: const [
                          DropdownMenuItem(
                            value: 'None',
                            child: Text('One time'),
                          ),
                          DropdownMenuItem(
                            value: 'Weekly',
                            child: Text('Weekly'),
                          ),
                          DropdownMenuItem(
                            value: 'Monthly',
                            child: Text('Monthly'),
                          ),
                          DropdownMenuItem(
                            value: 'Yearly',
                            child: Text('Yearly'),
                          ),
                        ],
                        onChanged: (v) => setState(() => _repeat = v ?? 'None'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: DropdownButtonFormField<int>(
                        initialValue: _remindersPerDay,
                        decoration: const InputDecoration(
                          labelText: 'Reminders per day',
                          prefixIcon: Icon(Icons.notifications_active_outlined),
                        ),
                        items: List.generate(
                          2,
                          (i) => DropdownMenuItem(
                            value: i,
                            child: Text(i == 0 ? 'Off (0)' : '$i per day'),
                          ),
                        ),
                        onChanged: (v) => setState(
                          () => _remindersPerDay = (v ?? 1).clamp(0, 1),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Row(
                      children: [
                        const Text('Reminder'),
                        const SizedBox(width: 8),
                        Switch(
                          value: _enabled,
                          onChanged: (v) => setState(() => _enabled = v),
                        ),
                      ],
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        bottomNavigationBar: Padding(
          padding: const EdgeInsets.all(16),
          child: PressableNeumorphic(
            borderRadius: 16,
            child: ElevatedButton.icon(
              onPressed: _canSave
                  ? () {
                      final data = <String, dynamic>{
                        'Name': _name.text.trim(),
                        'Amount':
                            double.tryParse(_amount.text.replaceAll(',', '')) ??
                            0.0,
                        'Due Date': _date.text,
                        'Time': _time.text,
                        'Repeat': _repeat,
                        'Enabled': _enabled,
                        'Note': _note.text.trim(),
                        'RemindersPerDay': _remindersPerDay,
                        if (widget.initial?['id'] != null)
                          'id': widget.initial!['id'],
                      };
                      Navigator.pop(context, data);
                    }
                  : null,
              icon: const Icon(Icons.save),
              label: const Text('Save Bill'),
            ),
          ),
        ),
      ),
    );
  }
}
