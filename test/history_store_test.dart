import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbomon/background/history_record.dart';
import 'package:turbomon/models/readings.dart';
import 'package:turbomon/services/history_store.dart';
import 'package:turbomon/services/monitor_hub.dart';

@Native<Int Function(Pointer<Uint8>, Pointer<Uint8>, Int)>(isLeaf: true)
external int setenv(Pointer<Uint8> name, Pointer<Uint8> value, int overwrite);

@Native<Int Function(Pointer<Uint8>)>(isLeaf: true)
external int unsetenv(Pointer<Uint8> name);

@Native<Void Function()>()
external void tzset();

Uint8List _cString(String s) => Uint8List.fromList([...s.codeUnits, 0]);

/// Switches this process's local time to the zone [tz] describes, or to the
/// system's when null. Dart has no call for that, so this goes through libc.
void _setTimeZone(String? tz) {
  final name = _cString('TZ');
  if (tz == null) {
    unsetenv(name.address);
  } else {
    setenv(name.address, _cString(tz).address, 1);
  }
  tzset();
}

void main() {
  late Directory dir;
  late HistoryStore store;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('turbomon-history');
    store = HistoryStore(dir);
  });

  tearDown(() => dir.deleteSync(recursive: true));

  Map<String, Object?> at(DateTime t, double cpu) => {
    't': t.millisecondsSinceEpoch,
    'cpu': cpu,
  };

  test('one file per day, read back in order within the window', () async {
    await store.append(at(DateTime(2026, 10, 9, 23, 59), 1));
    await store.append(at(DateTime(2026, 10, 10, 0, 1), 2));
    await store.append(at(DateTime(2026, 10, 10, 8), 3));
    expect(dir.listSync().map((f) => f.uri.pathSegments.last).toSet(), {
      '2026-10-09.jsonl',
      '2026-10-10.jsonl',
    });
    final read = await store.read(
      since: DateTime(2026, 10, 9, 23),
      until: DateTime(2026, 10, 10, 1),
    );
    expect(read.map((r) => r['cpu']), [1, 2]);
  });

  test('a truncated line is skipped', () async {
    await store.append(at(DateTime(2026, 10, 10, 1), 1));
    File(
      '${dir.path}/2026-10-10.jsonl',
    ).writeAsStringSync('{"t": 17', mode: FileMode.append);
    final read = await store.read(
      since: DateTime(2026, 10, 10),
      until: DateTime(2026, 10, 11),
    );
    expect(read, hasLength(1));
  });

  test('prune deletes days past retention', () async {
    await store.append(at(DateTime(2026, 10, 1), 1));
    await store.append(at(DateTime(2026, 10, 9), 1));
    await store.prune(7, DateTime(2026, 10, 10, 12));
    expect(dir.listSync().map((f) => f.uri.pathSegments.last), [
      '2026-10-09.jsonl',
    ]);
  });

  // Days of 23 and 25 hours only exist where clocks change, and the host may
  // be on UTC. So the groups below, and only they, run on Europe/Sofia's rules,
  // spelled out to not need zone data. Windows cannot switch and skips them.
  const sofia = 'EET-2EEST,M3.5.0/3,M10.5.0/4';
  final hostZone = Platform.environment['TZ'];
  final skip = Platform.isWindows ? 'needs setenv and tzset' : null;

  // Sofia's clock changes in 2026: forward on 29 March, back on 25 October.
  for (final (month, day, hours) in [(3, 29, 23), (10, 25, 25)]) {
    group('around a $hours-hour day', skip: skip, () {
      DateTime on(int offset, [int hour = 0, int minute = 0]) =>
          DateTime(2026, month, day + offset, hour, minute);

      setUpAll(() => _setTimeZone(sofia));
      tearDownAll(() => _setTimeZone(hostZone));

      // Without the time zone switch the tests below would prove nothing.
      setUp(() => expect(on(1).difference(on(0)).inHours, hours));

      test('read reaches its last hour', () async {
        await store.append(at(on(-1, 23, 45), 1));
        await store.append(at(on(0, 23, 15), 2));
        await store.append(at(on(0, 23, 45), 3));
        await store.append(at(on(1, 0, 15), 4));
        final read = await store.read(since: on(0, 23, 30), until: on(1));
        expect(read.map((r) => r['cpu']), [3]);
      });

      test('prune keeps it within retention, not the day before', () async {
        for (final offset in [-1, 0, 1]) {
          await store.append(at(on(offset, 12), 1));
        }
        await store.prune(1, on(1, 12));
        expect(dir.listSync().map((f) => f.uri.pathSegments.last).toSet(), {
          HistoryStore.fileNameFor(on(0)),
          HistoryStore.fileNameFor(on(1)),
        });
      });
    });
  }

  test('records drop nulls and rebuild into series', () {
    final t = DateTime(2026, 10, 10, 12);
    final r = historyRecord(
      SystemSample(
        time: t,
        cpu: const CpuReading(totalPercent: 33.333),
        battery: const BatteryReading(
          percent: 80,
          currentMa: -300,
          voltageMv: 4000,
        ),
      ),
      processes: const [
        ProcessInfo(
          pid: 1,
          user: 'u0_a1',
          name: 'app',
          cpuPercent: 25,
          rssBytes: 0,
          state: 'R',
        ),
      ],
    );
    expect(r['cpu'], 33.3);
    expect(r['cpuProxy'], isFalse);
    expect(r.containsKey('gpu'), isFalse);
    expect(r['batW'], -1.2);
    final series = seriesFromHistory([r]);
    expect(series[SeriesKey.cpu]!.latest!.value, 33.3);
    expect(series[SeriesKey.batteryPercent]!.latest!.value, 80);
    expect(processAveragesFromHistory([r, r])['app']!.average, 25);
    expect(historyCpuIsProxy([r]), isFalse);
  });

  test('append creates a missing folder', () async {
    final nested = HistoryStore(Directory('${dir.path}/a/b'));
    final t = DateTime(2026, 12, 23, 9);
    await nested.append(at(t, 5));
    await nested.append(at(t.add(const Duration(seconds: 5)), 6));
    final records = await nested.read(
      since: t.subtract(const Duration(hours: 1)),
      until: t.add(const Duration(hours: 1)),
    );
    expect(records.map((r) => r['cpu']), [5, 6]);
  });
}
