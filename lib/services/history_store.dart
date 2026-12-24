import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Background history: one JSON Lines file per local calendar day
/// (`2026-10-10.jsonl`) in the app's private folder. Each line is one sample
/// whose `t` is epoch ms.
class HistoryStore {
  HistoryStore(this.directory);

  final Directory directory;

  static String fileNameFor(DateTime t) =>
      '${t.year}-${t.month.toString().padLeft(2, '0')}-'
      '${t.day.toString().padLeft(2, '0')}.jsonl';

  Future<void> append(Map<String, Object?> record) async {
    final t = DateTime.fromMillisecondsSinceEpoch((record['t'] as num).toInt());
    final file = File(p.join(directory.path, fileNameFor(t)));
    final line = '${jsonEncode(record)}\n';
    // The background loop appends every few seconds, so the folder is only
    // created when a write finds it missing rather than checked every time.
    try {
      await file.writeAsString(line, mode: FileMode.append, flush: true);
    } on PathNotFoundException {
      await directory.create(recursive: true);
      await file.writeAsString(line, mode: FileMode.append, flush: true);
    }
  }

  /// Records with `since <= t <= until`, oldest first. Lines that do not
  /// parse (a write cut short by a kill) are skipped.
  Future<List<Map<String, Object?>>> read({
    required DateTime since,
    DateTime? until,
  }) async {
    final end = until ?? DateTime.now();
    final records = <Map<String, Object?>>[];
    for (final file in await _files()) {
      final day = _dayOf(file);
      if (day == null ||
          day.isAfter(end) ||
          _startOfDay(day, 1).isBefore(since)) {
        continue;
      }
      for (final line in await file.readAsLines()) {
        if (line.trim().isEmpty) continue;
        try {
          final r = (jsonDecode(line) as Map).cast<String, Object?>();
          final t = DateTime.fromMillisecondsSinceEpoch(
            (r['t'] as num).toInt(),
          );
          if (!t.isBefore(since) && !t.isAfter(end)) records.add(r);
        } on FormatException {
          continue;
        }
      }
    }
    records.sort((a, b) => (a['t'] as num).compareTo(b['t'] as num));
    return records;
  }

  /// Deletes the files of days more than [days] calendar days before [now]'s.
  Future<void> prune(int days, DateTime now) async {
    final cutoff = _startOfDay(now, -days);
    for (final file in await _files()) {
      final day = _dayOf(file);
      if (day != null && day.isBefore(cutoff)) await file.delete();
    }
  }

  Future<List<File>> _files() async {
    if (!await directory.exists()) return const [];
    return [
      await for (final e in directory.list())
        if (e is File && e.path.endsWith('.jsonl')) e,
    ]..sort((a, b) => a.path.compareTo(b.path));
  }

  /// When the local day [offset] days from [t]'s begins. Files are split at
  /// local midnight and a day lasts 23 or 25 hours when the clocks change, so
  /// this moves the date: a [Duration] of days always counts 24 hours each.
  static DateTime _startOfDay(DateTime t, int offset) =>
      DateTime(t.year, t.month, t.day + offset);

  static final _dayFile = RegExp(r'(\d{4})-(\d{2})-(\d{2})\.jsonl$');

  static DateTime? _dayOf(File file) {
    final m = _dayFile.firstMatch(file.path);
    if (m == null) return null;
    return DateTime(
      int.parse(m.group(1)!),
      int.parse(m.group(2)!),
      int.parse(m.group(3)!),
    );
  }
}
