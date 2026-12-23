import '../models/readings.dart';

enum ProcessSort {
  pid('PID'),
  name('Name'),
  user('User'),
  uid('UID'),
  cpu('CPU %'),
  rss('RSS'),
  state('State'),
  battery('mAh');

  const ProcessSort(this.label);
  final String label;
}

/// Inclusive bounds. Missing readings only match when no bound is set.
class ProcessRange {
  const ProcessRange({this.min, this.max});

  final num? min;
  final num? max;
  bool get active => min != null || max != null;
  bool get valid =>
      (min == null || (min!.isFinite && min! >= 0)) &&
      (max == null || (max!.isFinite && max! >= 0)) &&
      (min == null || max == null || min! <= max!);

  bool matches(num? value) =>
      !active ||
      (valid &&
          value != null &&
          value.isFinite &&
          (min == null || value >= min!) &&
          (max == null || value <= max!));
}

class ProcessFilters {
  const ProcessFilters({
    this.name = '',
    this.user = '',
    this.state = '',
    this.pid = const ProcessRange(),
    this.uid = const ProcessRange(),
    this.cpu = const ProcessRange(),
    this.rssMiB = const ProcessRange(),
    this.battery = const ProcessRange(),
  });

  final String name, user, state;
  final ProcessRange pid, uid, cpu, rssMiB, battery;

  bool get active =>
      [name, user, state].any((s) => s.trim().isNotEmpty) ||
      [pid, uid, cpu, rssMiB, battery].any((r) => r.active);

  bool matches(ProcessInfo p) => _FilterMatcher(this).matches(p);
}

/// [ProcessFilters] with its text queries normalised once, so filtering a
/// few hundred rows per sample does not trim and lowercase them per row.
class _FilterMatcher {
  _FilterMatcher(this.filters)
    : name = _needle(filters.name),
      user = _needle(filters.user),
      state = _needle(filters.state);

  final ProcessFilters filters;
  final String name, user, state;

  bool matches(ProcessInfo p) =>
      _contains(p.name, name) &&
      _contains(p.user, user) &&
      _contains(p.state, state) &&
      filters.pid.matches(p.pid) &&
      filters.uid.matches(p.uid) &&
      filters.cpu.matches(p.cpuPercent) &&
      filters.rssMiB.matches(p.rssBytes / (1024 * 1024)) &&
      filters.battery.matches(p.batteryMah);
}

String _needle(String query) => query.trim().toLowerCase();

bool _contains(String value, String needle) =>
    needle.isEmpty || value.toLowerCase().contains(needle);

/// Filters the entire sample, then sorts a copy. Unknown values stay last
/// in either direction; PID breaks ties so live rows do not shuffle randomly.
List<ProcessInfo> selectProcesses(
  Iterable<ProcessInfo> processes, {
  String query = '',
  ProcessFilters filters = const ProcessFilters(),
  ProcessSort sort = ProcessSort.cpu,
  bool ascending = false,
}) {
  final needle = _needle(query);
  final matcher = filters.active ? _FilterMatcher(filters) : null;
  bool found(ProcessInfo p) =>
      needle.isEmpty ||
      p.name.toLowerCase().contains(needle) ||
      '${p.pid}'.contains(needle) ||
      p.user.toLowerCase().contains(needle) ||
      '${p.uid ?? ''}'.contains(needle) ||
      p.state.toLowerCase().contains(needle);

  Object? value(ProcessInfo p) => switch (sort) {
    ProcessSort.pid => p.pid,
    ProcessSort.name => p.name.toLowerCase(),
    ProcessSort.user => p.user.toLowerCase(),
    ProcessSort.uid => p.uid,
    ProcessSort.cpu => p.cpuPercent.isFinite ? p.cpuPercent : null,
    ProcessSort.rss => p.rssBytes,
    ProcessSort.state => p.state.toLowerCase(),
    ProcessSort.battery => p.batteryMah?.isFinite == true ? p.batteryMah : null,
  };

  // Sort keys are computed once per row rather than twice per comparison;
  // name and user keys allocate a lowercase copy each time.
  final keyed = [
    for (final p in processes)
      if ((matcher == null || matcher.matches(p)) && found(p)) (p, value(p)),
  ];
  keyed.sort((a, b) {
    final av = a.$2, bv = b.$2;
    if (av == null && bv != null) return 1;
    if (bv == null && av != null) return -1;
    final compared = av == null
        ? 0
        : av is num
        ? av.compareTo(bv as num)
        : (av as String).compareTo(bv as String);
    return compared == 0
        ? a.$1.pid.compareTo(b.$1.pid)
        : ascending
        ? compared
        : -compared;
  });
  return [for (final k in keyed) k.$1];
}
