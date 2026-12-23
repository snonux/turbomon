import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbomon/models/settings.dart';
import 'package:turbomon/services/access.dart';
import 'package:turbomon/services/monitor_hub.dart';
import 'package:turbomon/services/system_reader.dart';

import 'support/fake_files.dart';
import 'support/fake_platform.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  MonitorHub hub(FakePlatform platform, AlertRule rule) {
    return MonitorHub(
      reader: SystemReader(
        platform: platform,
        access: AccessController(platform),
        files: FakeFiles({
          '/proc/meminfo': File('test/fixtures/meminfo.txt').readAsStringSync(),
        }),
      ),
      platform: platform,
      settings: const AppSettings(),
    )..applySettings(AppSettings(alerts: [rule]));
  }

  test(
    'an alert with Snapshot ticked saves one while the app is open',
    () async {
      final platform = FakePlatform();
      var snapshots = 0;
      final h = hub(
        platform,
        const AlertRule(
          metric: AlertMetric.ram,
          enabled: true,
          threshold: 1,
          durationSeconds: 0,
          autoSnapshot: true,
        ),
      )..onAutoSnapshot = () async => snapshots++;
      await h.tick();
      expect(h.firedAlerts, hasLength(1));
      expect(snapshots, 1);
      h.dispose();
    },
  );

  test('alerts without Snapshot ticked save nothing', () async {
    final platform = FakePlatform();
    var snapshots = 0;
    final h = hub(
      platform,
      const AlertRule(
        metric: AlertMetric.ram,
        enabled: true,
        threshold: 1,
        durationSeconds: 0,
      ),
    )..onAutoSnapshot = () async => snapshots++;
    await h.tick();
    expect(h.firedAlerts, hasLength(1));
    expect(snapshots, 0);
    h.dispose();
  });

  test('per-process averages stay bounded over a long session', () async {
    final platform = FakePlatform()
      ..shizuku = const {'running': true, 'granted': true};
    var tick = 0;
    platform.shell = (script) {
      if (!script.startsWith('top')) return '';
      // Every tick sees 100 short-lived processes with new names.
      final rows = [
        for (var i = 0; i < 100; i++)
          '${tick * 100 + i} root S 1.0 1M worker-$tick-$i',
      ];
      tick++;
      return 'PID USER S %CPU RES ARGS\n${rows.join('\n')}\n';
    };
    final access = AccessController(platform);
    await access.resolve(AccessMode.auto);
    final h = MonitorHub(
      reader: SystemReader(
        platform: platform,
        access: access,
        files: FakeFiles(),
      ),
      platform: platform,
      settings: const AppSettings(),
    );
    for (var i = 0; i < 12; i++) {
      await h.tick();
      // The process refresh runs unawaited; let it finish.
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
    }
    expect(h.processes, hasLength(100));
    expect(
      h.processAverages.length,
      lessThanOrEqualTo(MonitorHub.maxProcessAverages),
    );
    // The live processes are never the ones dropped.
    for (final p in h.processes) {
      expect(h.processAverages, contains(p.name));
    }
    h.dispose();
  });
}
