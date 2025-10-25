import 'dart:convert';
import 'dart:io';

import 'package:hive/hive.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;

import '../services/notification_service.dart';

/// Dump reschedule debug artifacts (persisted future plans and pending requests)
/// to a JSON file in the app documents directory and return the file path.
Future<String?> dumpRescheduleDebugToFile() async {
  try {
    final box = await Hive.openBox('budgetBox');
    final Map<String, dynamic> out = {};
    out['timestamp'] = DateTime.now().toIso8601String();

    // Collect persisted future plans
    final futurePlans = <String, dynamic>{};
    for (final k in box.keys.whereType<String>()) {
      if (k.startsWith('reschedule_future_plan_')) {
        futurePlans[k] = box.get(k);
      }
    }
    out['reschedule_future_plans'] = futurePlans;

    // Include debug dump keys if present
    out['reschedule_debug_dump'] = box.get('reschedule_debug_dump');
    out['reschedule_debug_count'] = box.get('reschedule_debug_count');

    // Pending requests
    try {
      final pending = await NotificationService().pendingRequests();
      out['pending_requests'] = pending
          .map(
            (p) => {
              'id': p.id,
              'title': p.title,
              'body': p.body,
              'payload': p.payload,
            },
          )
          .toList();
    } catch (e) {
      out['pending_requests_error'] = e.toString();
    }

    final dir = await getApplicationDocumentsDirectory();
    final filename =
        'budgetbuddy_resched_dump_${DateTime.now().toUtc().toIso8601String().replaceAll(':', '-')}.json';
    final filePath = p.join(dir.path, filename);
    final f = File(filePath);
    await f.writeAsString(const JsonEncoder.withIndent('  ').convert(out));
    return filePath;
  } catch (e) {
    // ignore: avoid_print
    print('[ReschedDebug][ERROR] dumpRescheduleDebugToFile failed: $e');
    return null;
  }
}
