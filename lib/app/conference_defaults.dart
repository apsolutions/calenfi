import 'dart:convert';
import 'dart:io';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../data/secure/data_dir.dart';
import '../services/diag_log.dart';

final conferenceDefaultsProvider =
    StateNotifierProvider<ConferenceDefaults, Map<String, String>>(
      (_) =>
          ConferenceDefaults(File('${configDir()}/conference-defaults.json')),
    );

/// Device-local preference keyed by calendar ID, including the host account
/// in the value (two Google accounts need not host the same Meet).
class ConferenceDefaults extends StateNotifier<Map<String, String>> {
  ConferenceDefaults(this.file) : super({}) {
    try {
      if (file.existsSync()) {
        state = Map<String, String>.from(
          jsonDecode(file.readAsStringSync()) as Map,
        );
      }
    } catch (e, s) {
      DiagLog.instance.error(
        'settings',
        'Cannot read conference defaults',
        e,
        s,
      );
    }
  }
  final File file;
  void set(String calendarId, String? option) {
    final next = {...state};
    if (option == null) {
      next.remove(calendarId);
    } else {
      next[calendarId] = option;
    }
    file.parent.createSync(recursive: true);
    File('${file.path}.tmp').writeAsStringSync(jsonEncode(next), flush: true);
    File('${file.path}.tmp').renameSync(file.path);
    state = next;
  }
}
