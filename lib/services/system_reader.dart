import 'dart:async';

import 'package:turbomon_platform/turbomon_platform.dart';

import '../models/monitor.dart';
import '../models/readings.dart';
import 'access.dart';
import 'battery_math.dart';
import 'file_source.dart';
import 'proc_parsers.dart';

/// Takes one [SystemSample] at a time. Rates (CPU %, network, disk I/O) are
/// deltas against the previous call, so the first sample has none of them.
///
/// Plain files are read directly; with Shizuku or root the protected ones
/// (/proc/stat, /proc/diskstats, thermal zones, GPU sysfs) are fetched in one
/// batched shell script per tick.
class SystemReader {
  SystemReader({
    required this.platform,
    required this.access,
    this.files = const LocalFileSource(),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final TurboMonPlatform platform;
  final AccessController access;
  final FileSource files;
  final DateTime Function() _clock;

  static const _marker = '@@TM@@';
  static const gpuBusyPaths = [
    '/sys/class/kgsl/kgsl-3d0/gpu_busy_percentage',
    '/sys/class/kgsl/kgsl-3d0/gpubusy',
    '/sys/class/misc/mali0/device/utilization',
    '/sys/kernel/gpu/gpu_busy',
    '/sys/devices/platform/gpu/utilization',
  ];
  static const gpuClockPaths = [
    '/sys/class/kgsl/kgsl-3d0/gpuclk',
    '/sys/kernel/gpu/gpu_clock',
    '/sys/class/misc/mali0/device/clock',
  ];

  /// How long [batteryByUid] reuses its last answer: `dumpsys batterystats`
  /// is one of the most expensive commands TurboMon runs, and its estimates
  /// barely move within a minute.
  static const batteryStatsTtl = Duration(minutes: 1);

  int? _coreCount;
  Map<int, CpuTimes>? _lastStat;

  /// cpuinfo_min/max_freq never change at runtime, so each core's pair is
  /// read once and only scaling_cur_freq is read per tick.
  final Map<int, ({int? min, int? max})> _frequencyLimits = {};

  /// The first readable unprivileged GPU busy file; [_gpuProbed] is set once
  /// every path was tried, so a phone that blocks all of them (most do) is
  /// not probed again on every tick.
  String? _gpuPath;
  bool _gpuProbed = false;

  /// Readable thermal zones as directory and sensor type. Types are fixed,
  /// so only each zone's temp is read per tick.
  List<({String dir, String type})>? _zones;

  ({DateTime at, Map<int, double> mah})? _batteryStats;

  ({DateTime at, Map<String, Object?> raw})? _lastTraffic;
  ({DateTime at, DiskCounters counters})? _lastDisk;
  ({DateTime at, int read, int write})? _lastSelfIo;

  /// Samples [monitors] (all by default).
  Future<SystemSample> sample({Set<Monitor> monitors = const {}}) async {
    bool want(Monitor m) => monitors.isEmpty || monitors.contains(m);
    final now = _clock();
    // The privileged shell is the slowest source by far, so everything that
    // does not depend on it (battery, memory, network) runs alongside it
    // instead of waiting for it. All futures join one Future.wait, so an
    // error in any of them surfaces from sample() as before.
    final privileged = _privilegedSections(
      stat: want(Monitor.cpu),
      disk: want(Monitor.diskIo),
      thermal: want(Monitor.temperature),
      gpu: want(Monitor.gpu),
    );
    // Battery temperature also feeds the temperature monitor.
    final battery = want(Monitor.battery) || want(Monitor.temperature)
        ? _battery()
        : Future<BatteryReading?>.value();
    final results = await Future.wait<Object?>([
      want(Monitor.cpu)
          ? privileged.then((p) => _cpu(p['stat']))
          : Future.value(),
      want(Monitor.ram) ? _memory() : Future.value(),
      want(Monitor.gpu)
          ? privileged.then((p) => _gpu(p['gpu']))
          : Future.value(),
      want(Monitor.network) ? _network(now) : Future.value(),
      want(Monitor.temperature)
          ? Future.wait<Object?>([privileged, battery]).then(
              (r) => _thermal(
                (r[0]! as Map<String, String>)['thermal'],
                (r[1] as BatteryReading?)?.temperatureC,
              ),
            )
          : Future.value(),
      want(Monitor.diskIo)
          ? privileged.then((p) => _diskIo(now, p['disk']))
          : Future.value(),
      battery,
    ]);
    return SystemSample(
      time: now,
      cpu: results[0] as CpuReading?,
      memory: results[1] as MemoryReading?,
      gpu: results[2] as GpuReading?,
      battery: want(Monitor.battery) ? results[6] as BatteryReading? : null,
      network: results[3] as NetworkRate?,
      thermal: results[4] as ThermalReading?,
      diskIo: results[5] as DiskIoReading?,
    );
  }

  /// The top-style process list; empty without Shizuku or root, since
  /// Android hides other apps' /proc entries from normal apps.
  Future<List<ProcessInfo>> processes({int? limit}) async {
    if (limit != null && limit <= 0) return const [];
    if (access.runner == null) return const [];
    const top = 'top -b -n 1 -q -o PID,USER,S,%CPU,RES,ARGS -s 4';
    try {
      // Extra rows, since TurboMon's own probes are dropped below.
      final out = await access.run(
        limit == null ? top : '$top -m ${limit + 2}',
      );
      bool own(ProcessInfo p) =>
          p.name.startsWith(top) || p.name.contains(_marker);
      final rows = parseTop(out).where((p) => !own(p));
      // Background sampling can request a small list. Foreground filtering
      // needs the entire sample, including processes with little CPU use.
      return (limit == null ? rows : rows.take(limit)).toList();
    } on Object {
      return const [];
    }
  }

  /// Raw `dumpsys` output for snapshots, keyed by service; empty when
  /// unprivileged.
  Future<Map<String, String>> diagnostics() async {
    if (access.runner == null) return const {};
    const commands = {
      'batterystats': 'dumpsys batterystats --charged | head -c 60000',
      'cpuinfo': 'dumpsys cpuinfo | head -c 20000',
      'wakelocks': "dumpsys power | grep -iE 'wake ?lock' | head -c 20000",
    };
    final script = commands.entries
        .map((e) => 'echo "$_marker ${e.key}"; ${e.value}')
        .join('\n');
    try {
      return splitSections(await access.run(script), _marker);
    } on Object {
      return const {};
    }
  }

  /// Estimated mAh per uid from batterystats, for the process table. The
  /// answer is reused for [batteryStatsTtl]; [fresh] forces a new reading.
  Future<Map<int, double>> batteryByUid({bool fresh = false}) async {
    if (access.runner == null) return const {};
    final now = _clock();
    final cached = _batteryStats;
    if (!fresh &&
        cached != null &&
        now.difference(cached.at) < batteryStatsTtl) {
      return cached.mah;
    }
    final mah = await _readBatteryStats();
    // Failures are not cached, so the next call tries again.
    if (mah.isNotEmpty) _batteryStats = (at: now, mah: mah);
    return mah;
  }

  Future<Map<int, double>> _readBatteryStats() async {
    try {
      return parseBatteryStatsPower(
        await access.run(
          // Only the "Estimated power use" section has `UID x: mAh` lines.
          "dumpsys batterystats --charged | grep -E '^ +UID [0-9a-z]+: [0-9.]+'",
        ),
      );
    } on Object {
      return const {};
    }
  }

  Future<Map<String, String>> _privilegedSections({
    required bool stat,
    required bool disk,
    required bool thermal,
    required bool gpu,
  }) async {
    if (access.runner == null) return const {};
    final parts = <String>[
      if (stat) 'echo "$_marker stat"; cat /proc/stat',
      if (disk) 'echo "$_marker disk"; cat /proc/diskstats',
      if (thermal)
        'echo "$_marker thermal"; for z in /sys/class/thermal/thermal_zone*; '
            r'do printf "%s\t%s\n" "$(cat $z/type)" "$(cat $z/temp)"; done',
      if (gpu)
        'echo "$_marker gpu"; for f in ${gpuBusyPaths.join(' ')}; '
            r'do [ -r $f ] && { echo "$f"; cat $f; break; }; done; '
            'for f in ${gpuClockPaths.join(' ')}; '
            r'do [ -r $f ] && { echo "clock $(cat $f)"; break; }; done',
    ];
    if (parts.isEmpty) return const {};
    try {
      return splitSections(await access.run(parts.join('\n')), _marker);
    } on Object {
      return const {};
    }
  }

  Future<CpuReading> _cpu(String? privilegedStat) async {
    final cores = _coreCount ??= await _countCores();
    final stat = privilegedStat ?? await files.read('/proc/stat');
    double? total;
    var perCore = const <double>[];
    if (stat != null) {
      final times = parseProcStat(stat);
      final last = _lastStat;
      if (last != null && times.containsKey(-1) && last.containsKey(-1)) {
        total = times[-1]!.percentSince(last[-1]!);
        perCore = [
          for (var i = 0; i < cores; i++)
            if (times[i] != null && last[i] != null)
              times[i]!.percentSince(last[i]!)
            else
              0,
        ];
      }
      if (times.isNotEmpty) _lastStat = times;
    }
    final frequencies = await Future.wait([
      for (var i = 0; i < cores; i++) _frequency(i),
    ]);
    return CpuReading(
      totalPercent: total,
      corePercents: perCore,
      frequencies: frequencies,
      coreCount: cores,
    );
  }

  static final _lastNumber = RegExp(r'(\d+)\s*$');

  Future<int> _countCores() async {
    final present = await files.read('/sys/devices/system/cpu/present');
    // Format: "0-7" or "0".
    final m = _lastNumber.firstMatch(present?.trim() ?? '');
    if (m != null) return int.parse(m.group(1)!) + 1;
    final device = await platform.device();
    return (device['cores'] as int?) ?? 1;
  }

  Future<CoreFrequency> _frequency(int core) async {
    final base = '/sys/devices/system/cpu/cpu$core/cpufreq';
    Future<int?> read(String name) async =>
        int.tryParse((await files.read('$base/$name'))?.trim() ?? '');
    // Emulators expose cpufreq with placeholder values in the single digits.
    int? plausible(int? khz) => khz != null && khz >= 1000 ? khz : null;
    final known = _frequencyLimits[core];
    final values = await Future.wait([
      read('scaling_cur_freq'),
      if (known == null) ...[
        read('cpuinfo_min_freq'),
        read('cpuinfo_max_freq'),
      ],
    ]);
    var limits = known;
    if (limits == null) {
      limits = (min: plausible(values[1]), max: plausible(values[2]));
      // Only a complete pair is kept; an offline core may answer later.
      if (limits.min != null && limits.max != null) {
        _frequencyLimits[core] = limits;
      }
    }
    return CoreFrequency(
      index: core,
      currentKHz: plausible(values[0]),
      minKHz: limits.min,
      maxKHz: limits.max,
    );
  }

  Future<MemoryReading?> _memory() async {
    final meminfo = await files.read('/proc/meminfo');
    final parsed = meminfo == null
        ? null
        : memoryFromMeminfo(parseMeminfo(meminfo));
    if (parsed != null) return parsed;
    final m = await platform.memory();
    final total = (m['total'] as num?)?.toInt();
    if (total == null) return null;
    return MemoryReading(
      totalBytes: total,
      availableBytes: (m['available'] as num?)?.toInt() ?? 0,
    );
  }

  Future<GpuReading?> _gpu(String? privileged) async {
    var text = privileged;
    if (text == null || text.trim().isEmpty) text = await _unprivilegedGpu();
    if (text == null || text.trim().isEmpty) return null;
    final lines = text.trim().split('\n');
    final busyLine = lines.length > 1 && !lines[1].startsWith('clock ')
        ? lines[1]
        : null;
    final clockLine = lines.firstWhere(
      (l) => l.startsWith('clock '),
      orElse: () => '',
    );
    final busy = busyLine == null ? null : parseGpuBusy(busyLine);
    final clock = int.tryParse(clockLine.replaceFirst('clock ', '').trim());
    if (busy == null && clock == null) return null;
    return GpuReading(
      busyPercent: busy,
      // kgsl reports Hz, Samsung MHz.
      frequencyMHz: clock == null
          ? null
          : (clock > 100000 ? clock ~/ 1000000 : clock),
      source: lines.first.startsWith('/') ? lines.first : 'sysfs',
    );
  }

  /// Unprivileged GPU attempt; SELinux blocks these files on most phones,
  /// which is remembered after the first pass.
  Future<String?> _unprivilegedGpu() async {
    final known = _gpuPath;
    if (known != null) {
      final value = await files.read(known);
      if (value != null) return '$known\n$value';
      // Lost access (unlikely); probe once more from the start.
      _gpuPath = null;
      _gpuProbed = false;
    }
    if (_gpuProbed) return null;
    _gpuProbed = true;
    for (final path in gpuBusyPaths) {
      final value = await files.read(path);
      if (value != null) {
        _gpuPath = path;
        return '$path\n$value';
      }
    }
    return null;
  }

  Future<BatteryReading?> _battery() async {
    final b = await platform.battery();
    if (b.isEmpty) return null;
    final charging = b['charging'] as bool? ?? false;
    return BatteryReading(
      percent: (b['percent'] as num?)?.toDouble(),
      status: b['status'] as String? ?? 'unknown',
      charging: charging,
      plugged: b['plugged'] as String?,
      health: b['health'] as String?,
      temperatureC: (b['temperatureC'] as num?)?.toDouble(),
      voltageMv: (b['voltageMv'] as num?)?.toInt(),
      currentMa: normaliseCurrentMa(
        b['currentNow'] as num?,
        charging: charging,
      ),
      screenOn: b['screenOn'] as bool?,
    );
  }

  Future<NetworkRate?> _network(DateTime now) async {
    final raw = await platform.traffic();
    final last = _lastTraffic;
    _lastTraffic = (at: now, raw: raw);
    if (last == null) return null;
    final seconds = now.difference(last.at).inMilliseconds / 1000;
    if (seconds <= 0) return null;
    double rate(String key) {
      final a = (last.raw[key] as num?)?.toDouble() ?? 0;
      final b = (raw[key] as num?)?.toDouble() ?? 0;
      // Counters reset when an interface goes away; never report negatives.
      return a < 0 || b < a ? 0 : (b - a) / seconds;
    }

    return NetworkRate(
      rxBps: rate('totalRx'),
      txBps: rate('totalTx'),
      mobileRxBps: rate('mobileRx'),
      mobileTxBps: rate('mobileTx'),
    );
  }

  Future<ThermalReading> _thermal(
    String? privileged,
    double? batteryTemp,
  ) async {
    final t = await platform.thermal();
    var zones = privileged == null
        ? const <ThermalZone>[]
        : parseThermalZones(privileged);
    if (zones.isEmpty) zones = await _readableZones();
    if (batteryTemp != null) {
      zones = [ThermalZone('battery', batteryTemp), ...zones];
    }
    return ThermalReading(
      status: (t['status'] as num?)?.toInt(),
      headroom: (t['headroom'] as num?)?.toDouble(),
      zones: _dedupe(zones),
    );
  }

  Future<List<ThermalZone>> _readableZones() async {
    final known = _zones ??= await _listZones();
    final temps = await Future.wait([
      for (final z in known) files.read('${z.dir}/temp'),
    ]);
    return [
      for (var i = 0; i < known.length; i++)
        if (temps[i] case final temp?)
          if (parseThermalTemp(temp) case final celsius?)
            ThermalZone(known[i].type, celsius),
    ];
  }

  /// Zones whose type is readable, listed once: the set of sensors is fixed.
  Future<List<({String dir, String type})>> _listZones() async {
    final dirs = await files.list('/sys/class/thermal', 'thermal_zone');
    final types = await Future.wait([
      for (final dir in dirs) files.read('$dir/type'),
    ]);
    return [
      for (var i = 0; i < dirs.length; i++)
        if (types[i] case final type?) (dir: dirs[i], type: type.trim()),
    ];
  }

  /// Kernels often list a sensor under the same type several times; keep the
  /// hottest of each so the list stays readable.
  List<ThermalZone> _dedupe(List<ThermalZone> zones) {
    final byName = <String, ThermalZone>{};
    for (final z in zones) {
      final seen = byName[z.name];
      if (seen == null || z.celsius > seen.celsius) byName[z.name] = z;
    }
    return byName.values.toList();
  }

  Future<DiskIoReading?> _diskIo(DateTime now, String? privileged) async {
    final counters = privileged == null ? null : parseDiskstats(privileged);
    if (counters != null) {
      final last = _lastDisk;
      _lastDisk = (at: now, counters: counters);
      if (last == null) return null;
      final s = now.difference(last.at).inMilliseconds / 1000;
      if (s <= 0) return null;
      final c = counters, p = last.counters;
      // /proc/diskstats counts 512-byte sectors regardless of the device.
      return DiskIoReading(
        readBps: (c.readSectors - p.readSectors) * 512 / s,
        writeBps: (c.writeSectors - p.writeSectors) * 512 / s,
        readOps: (c.reads - p.reads) / s,
        writeOps: (c.writes - p.writes) / s,
        scope: 'device',
      );
    }
    final io = await files.read('/proc/self/io');
    final own = io == null ? null : parseProcIo(io);
    if (own == null) return null;
    final last = _lastSelfIo;
    _lastSelfIo = (at: now, read: own.read, write: own.write);
    if (last == null) return null;
    final s = now.difference(last.at).inMilliseconds / 1000;
    if (s <= 0) return null;
    return DiskIoReading(
      readBps: (own.read - last.read) / s,
      writeBps: (own.write - last.write) / s,
      scope: 'self',
    );
  }
}
