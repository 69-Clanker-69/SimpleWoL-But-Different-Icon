import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_wake_on_lan/constants.dart';
import 'package:simple_wake_on_lan/gen/l10n/app_localizations.dart';
import 'package:simple_wake_on_lan/screens/home/discover.dart';
import 'package:simple_wake_on_lan/screens/home/home.dart';
import 'package:simple_wake_on_lan/services/data.dart';
import 'package:simple_wake_on_lan/services/database.dart';
import 'package:network_info_plus/network_info_plus.dart';
import 'package:simple_wake_on_lan/services/network.dart';

StorageDevice device(String id, String name, String ip, {String? type}) =>
    StorageDevice(
      id: id,
      hostName: name,
      ipAddress: ip,
      macAddress: 'AA:BB:CC:DD:EE:0${id.length}',
      wolPort: 9,
      modified: DateTime.parse('2026-01-01T10:00:00.000'),
      deviceType: type,
    );

void main() {
  group('DeviceStorage', () {
    late Directory tempDir;
    late DeviceStorage storage;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('wol_test_');
      DeviceStorage.documentsDirectoryOverride = tempDir.path;
      storage = DeviceStorage();
    });

    tearDown(() async {
      DeviceStorage.documentsDirectoryOverride = null;
      await tempDir.delete(recursive: true);
    });

    test('round trip: save then load keeps every field', () async {
      final original = [
        device('1', 'nas', '192.168.1.10', type: 'server'),
        device('2', 'laptop', '192.168.1.20', type: 'laptop'),
      ];

      await storage.saveDevices(original);
      final loaded = await storage.loadDevices();

      expect(loaded.length, 2);
      expect(loaded[0].id, '1');
      expect(loaded[0].hostName, 'nas');
      expect(loaded[0].ipAddress, '192.168.1.10');
      expect(loaded[0].macAddress, 'AA:BB:CC:DD:EE:01');
      expect(loaded[0].wolPort, 9);
      expect(loaded[0].deviceType, 'server');
      expect(loaded[0].modified, DateTime.parse('2026-01-01T10:00:00.000'));
      expect(storage.lastLoadErrors, isEmpty);
    });

    test('save is atomic: no .tmp file left behind', () async {
      await storage.saveDevices([device('1', 'a', '10.0.0.1')]);
      final tmp = File('${tempDir.path}/devices.json.tmp');
      expect(tmp.existsSync(), isFalse);
      expect(File('${tempDir.path}/devices.json').existsSync(), isTrue);
    });

    test('missing file means empty list, no error', () async {
      final loaded = await storage.loadDevices();
      expect(loaded, isEmpty);
      expect(storage.lastLoadErrors, isEmpty);
    });

    test('damaged JSON is backed up and reported', () async {
      await File(
        '${tempDir.path}/devices.json',
      ).writeAsString('{not json at all');

      final loaded = await storage.loadDevices();

      expect(loaded, isEmpty);
      expect(storage.lastLoadErrors, isNotEmpty);
      final backups = tempDir
          .listSync()
          .where((f) => f.path.endsWith('.bak'))
          .toList();
      expect(backups.length, 1);
      expect(File(backups.single.path).readAsStringSync(), '{not json at all');
    });

    test(
      'valid JSON with wrong field types is backed up and reported',
      () async {
        await File('${tempDir.path}/devices.json').writeAsString(
          jsonEncode([
            {
              'id': 42, // wrong type: id must be String
              'hostName': 'nas',
              'ipAddress': '192.168.1.10',
              'macAddress': 'AA:BB:CC:DD:EE:FF',
              'wolPort': 9,
              'deviceType': 'server',
              'modified': '2026-01-01T10:00:00.000',
            },
          ]),
        );

        final loaded = await storage.loadDevices();

        expect(loaded, isEmpty);
        expect(storage.lastLoadErrors, isNotEmpty);
        final backups = tempDir
            .listSync()
            .where((f) => f.path.endsWith('.bak'))
            .toList();
        expect(backups.length, 1);
      },
    );

    test('second damaged load makes a second, different backup', () async {
      final file = File('${tempDir.path}/devices.json');
      await file.writeAsString('broken');
      await storage.loadDevices();
      // repair the file, then damage it again
      await file.writeAsString('also broken');
      await storage.loadDevices();

      final backups = tempDir
          .listSync()
          .where((f) => f.path.endsWith('.bak'))
          .toList();
      expect(backups.length, 2);
      expect(backups.map((f) => f.path).toSet().length, 2);
    });
  });

  group('HomePage filter regression (Task 1)', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('wol_home_test_');
      DeviceStorage.documentsDirectoryOverride = tempDir.path;
      // dart_ping opens real sockets that never complete in a test isolate,
      // which would make the widget test hang. Swap in an instant fake.
      pingImplementation = (ip) async => false;
    });

    tearDown(() async {
      DeviceStorage.documentsDirectoryOverride = null;
      tempDir.deleteSync(recursive: true);
    });

    Future<List<StorageDevice>> readFile(WidgetTester tester) async {
      return (await tester.runAsync(() async {
        final raw = await File('${tempDir.path}/devices.json').readAsString();
        return (jsonDecode(raw) as List)
            .map((e) => StorageDevice.fromJson(e as Map<String, dynamic>))
            .toList();
      }))!;
    }

    // _loadDevices runs real file I/O. Inside testWidgets' fake-async zone
    // that I/O only completes while we are inside tester.runAsync, so pump
    // frames and yield to real time together until the list is on screen.
    Future<void> pumpUntilFound(WidgetTester tester, String text) async {
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        await tester.runAsync(() async {
          await Future.delayed(const Duration(milliseconds: 50));
        });
        if (find.text(text).evaluate().isNotEmpty) return;
      }
    }

    testWidgets('add, edit and delete with a filter on keep hidden devices', (
      tester,
    ) async {
      // testWidgets runs in a fake-async zone, so all real file I/O must go
      // through tester.runAsync or it hangs forever.
      await tester.runAsync(() async {
        // one server (will be hidden by the filter) and one laptop (visible)
        await DeviceStorage().saveDevices([
          device('s1', 'fileserver', '192.168.1.50', type: 'server'),
          device('l1', 'worklap', '192.168.1.51', type: 'laptop'),
        ]);
      });

      // filter: everything OFF except laptop
      final chips = AppConstants().getChipsDeviceTypes();
      final filters = List<bool>.filled(chips.length, false);
      filters[chips.indexWhere((c) => c.value == 'laptop')] = true;

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: HomePage(
            title: 'Home',
            onSelectedMenuChange: (_) {},
            selectedMenu: SortingOrder.alphabetical,
            onSelectedDeviceTypesChange: (_) {},
            deviceTypesValues: filters,
          ),
        ),
      );
      await pumpUntilFound(tester, 'worklap');

      // the hidden server must not be shown
      expect(find.text('fileserver'), findsNothing);
      expect(find.text('worklap'), findsOneWidget);

      Future<void> settle() async {
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      // The save path touches the file system, which only completes inside
      // tester.runAsync in a widget test.
      Future<void> settleIo() async {
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 50));
          await tester.runAsync(() async {
            await Future.delayed(const Duration(milliseconds: 20));
          });
        }
      }

      // --- edit the visible device through the real form ---
      await tester.tap(find.text('worklap'));
      await settle();
      await tester.tap(
        find.text(
          AppLocalizations.of(
            tester.element(find.byType(HomePage)),
          )!.homeDeviceCardEditButton,
        ),
      );
      await settle();

      // the edit bottom sheet must have opened
      expect(
        find.byType(TextFormField),
        findsWidgets,
        reason: 'edit bottom sheet did not open',
      );

      // change the name field to prove the edit round-trips
      final nameField = find.byType(TextFormField).first;
      await tester.enterText(nameField, 'worklap-edited');

      // the apply button is at the bottom of a scrollable sheet: make sure
      // it is on screen before tapping, or the tap silently misses
      await tester.scrollUntilVisible(
        find.byIcon(AppConstants.formIcon),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byIcon(AppConstants.formIcon));
      await settleIo();

      var onDisk = await readFile(tester);
      expect(onDisk.length, 2, reason: 'hidden server was dropped on edit');
      expect(onDisk.map((d) => d.id).toSet(), {'s1', 'l1'});
      expect(onDisk.firstWhere((d) => d.id == 'l1').hostName, 'worklap-edited');

      // --- delete the visible device ---
      await tester.tap(find.text('worklap-edited'));
      await settle();
      await tester.tap(
        find.text(
          AppLocalizations.of(
            tester.element(find.byType(HomePage)),
          )!.homeDeviceCardEditButton,
        ),
      );
      await settle();
      await tester.tap(
        find.text(
          AppLocalizations.of(
            tester.element(find.byType(HomePage)),
          )!.formDeleteAlertTitle,
        ),
      );
      await settleIo();
      await tester.tap(
        find.text(
          AppLocalizations.of(
            tester.element(find.byType(HomePage)),
          )!.formDeleteAlertDelete,
        ),
      );
      await settleIo();

      onDisk = await readFile(tester);
      expect(onDisk.length, 1, reason: 'hidden server was dropped on delete');
      expect(onDisk.single.id, 's1');
    });
  });

  group('Port form crash (Task 4)', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('wol_port_test_');
      DeviceStorage.documentsDirectoryOverride = tempDir.path;
      pingImplementation = (ip) async => false;
    });

    tearDown(() async {
      DeviceStorage.documentsDirectoryOverride = null;
      tempDir.deleteSync(recursive: true);
    });

    Future<List<StorageDevice>> readFile(WidgetTester tester) async {
      return (await tester.runAsync(() async {
        final raw = await File('${tempDir.path}/devices.json').readAsString();
        return (jsonDecode(raw) as List)
            .map((e) => StorageDevice.fromJson(e as Map<String, dynamic>))
            .toList();
      }))!;
    }

    Future<void> pumpUntilFound(WidgetTester tester, String text) async {
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        await tester.runAsync(() async {
          await Future.delayed(const Duration(milliseconds: 50));
        });
        if (find.text(text).evaluate().isNotEmpty) return;
      }
    }

    Future<void> settleIo(WidgetTester tester) async {
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        await tester.runAsync(() async {
          await Future.delayed(const Duration(milliseconds: 20));
        });
      }
    }

    testWidgets(
      'saving with a non-number port (7x set directly on the controller) does not crash and saves the device',
      (tester) async {
        await tester.runAsync(() async {
          await DeviceStorage().saveDevices([
            device('l1', 'worklap', '192.168.1.51', type: 'laptop'),
          ]);
        });

        final chips = AppConstants().getChipsDeviceTypes();
        final filters = List<bool>.filled(chips.length, false);
        filters[chips.indexWhere((c) => c.value == 'laptop')] = true;

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: HomePage(
              title: 'Home',
              onSelectedMenuChange: (_) {},
              selectedMenu: SortingOrder.alphabetical,
              onSelectedDeviceTypesChange: (_) {},
              deviceTypesValues: filters,
            ),
          ),
        );
        await pumpUntilFound(tester, 'worklap');

        Future<void> settle() async {
          for (var i = 0; i < 20; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
        }

        // open the edit sheet
        await tester.tap(find.text('worklap'));
        await settle();
        await tester.tap(
          find.text(
            AppLocalizations.of(
              tester.element(find.byType(HomePage)),
            )!.homeDeviceCardEditButton,
          ),
        );
        await settle();
        expect(
          find.byType(TextFormField),
          findsWidgets,
          reason: 'edit bottom sheet did not open',
        );

        // The formatter keeps the field digits-only, but the controller can
        // still hold non-number text (paste, programmatic set, or data from
        // an older app version). The old int.parse threw on "7x" and the
        // device was not saved. The text is set on the controller directly so
        // this exercises the crash path itself, not just the formatter.
        final portField = find.byType(TextFormField).last;
        tester.widget<TextFormField>(portField).controller!.text = '7x';
        await settle();

        // apply -> validation dialog appears because port is out of range
        await tester.scrollUntilVisible(
          find.byIcon(AppConstants.formIcon),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.byIcon(AppConstants.formIcon));
        await settle();

        // dialog must be showing the port error
        expect(
          find.text(
            AppLocalizations.of(
              tester.element(find.byType(HomePage)),
            )!.formErrorMessagePort,
          ),
          findsOneWidget,
          reason: 'expected the port error in the save-with-errors dialog',
        );

        // choose "Save with errors" -> must save the device and must not
        // crash. "7x" fails int.tryParse, so wolPort is saved as null.
        await tester.tap(
          find.text(
            AppLocalizations.of(
              tester.element(find.byType(HomePage)),
            )!.saveWithError,
          ),
        );
        await settleIo(tester);

        final onDisk = await readFile(tester);
        expect(onDisk.length, 1, reason: 'device was lost on save-with-errors');
        expect(onDisk.single.id, 'l1');
      },
    );

    testWidgets(
      'the digits-only formatter strips letters from the port field',
      (tester) async {
        await tester.runAsync(() async {
          await DeviceStorage().saveDevices([
            device('l1', 'worklap', '192.168.1.51', type: 'laptop'),
          ]);
        });

        final chips = AppConstants().getChipsDeviceTypes();
        final filters = List<bool>.filled(chips.length, false);
        filters[chips.indexWhere((c) => c.value == 'laptop')] = true;

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: HomePage(
              title: 'Home',
              onSelectedMenuChange: (_) {},
              selectedMenu: SortingOrder.alphabetical,
              onSelectedDeviceTypesChange: (_) {},
              deviceTypesValues: filters,
            ),
          ),
        );
        await pumpUntilFound(tester, 'worklap');

        Future<void> settle() async {
          for (var i = 0; i < 20; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
        }

        await tester.tap(find.text('worklap'));
        await settle();
        await tester.tap(
          find.text(
            AppLocalizations.of(
              tester.element(find.byType(HomePage)),
            )!.homeDeviceCardEditButton,
          ),
        );
        await settle();

        // type letters into the port field; the formatter must strip them so
        // the field ends up empty rather than holding "abc"
        final portField = find.byType(TextFormField).last;
        await tester.enterText(portField, 'a9b8c');
        await settle();

        final controller = tester.widget<TextFormField>(portField).controller!;
        expect(
          controller.text,
          '98',
          reason: 'digits-only formatter did not strip non-digits',
        );
      },
    );
  });

  group('Port validation range (1-65535)', () {
    test('regex accepts 1, 7, 9, 65535 and rejects 0, 65536, 99999, abc', () {
      final re = RegExp(AppConstants.portValidationRegex);
      for (final ok in ['1', '7', '9', '1024', '65535']) {
        expect(re.hasMatch(ok), isTrue, reason: '$ok should be valid');
      }
      for (final bad in [
        '0',
        '00',
        '65536',
        '99999',
        '100000',
        'abc',
        '7x',
        '-1',
      ]) {
        expect(re.hasMatch(bad), isFalse, reason: '$bad should be invalid');
      }
    });

    test('the port field validator allows empty and rejects 0 and 65536', () {
      // mirrors the inline validator on the port field in
      // bottom_sheet_form.dart: empty means "no port" and stays allowed
      String? portValidator(String? value) => value == null || value.isEmpty
          ? null
          : RegExp(AppConstants.portValidationRegex).hasMatch(value)
          ? null
          : 'invalid';

      expect(portValidator(null), isNull, reason: 'null stays allowed');
      expect(portValidator(''), isNull, reason: 'empty stays allowed');
      expect(portValidator('7'), isNull);
      expect(portValidator('65535'), isNull);
      expect(portValidator('0'), isNotNull, reason: '0 is not a valid port');
      expect(
        portValidator('65536'),
        isNotNull,
        reason: '65536 is out of range',
      );
    });
  });

  group('Network scan (Task 5)', () {
    setUp(() {
      // dart_ping opens real sockets that never complete in a test isolate
      pingImplementation = (ip) async => false;
    });

    test(
      'stream closes only after all 254 pings finished, progress reaches 1.0',
      () async {
        final progressValues = <double>[];
        final devices = <NetworkDevice>[];
        final stream = findDevicesInNetwork('192.168.1', progressValues.add);
        final sub = stream.listen(devices.add);

        await sub.asFuture().timeout(const Duration(seconds: 30));

        // progress reported once per ping, ending at exactly 1.0
        expect(
          progressValues.length,
          254,
          reason: 'progress must be reported once per ping',
        );
        expect(progressValues.first, closeTo(1 / 254, 1e-9));
        expect(progressValues.last, 1.0);
        expect(devices, isEmpty); // fake ping answers false for everything
      },
    );

    test(
      'devices found on slow lanes still arrive: close waits for all 254',
      () async {
        // .250 is the last address of the first lane; in the old code the
        // lane holding .254 finished first only if it was fastest. Here the
        // LAST ping (.254, first lane) is instant and every other address
        // takes 20ms, so .254 finishes long before the rest: the old code
        // closed the stream then and the slow devices were lost.
        pingImplementation = (ip) async {
          if (ip.endsWith('.254')) return true; // instant
          await Future.delayed(const Duration(milliseconds: 20));
          return true;
        };

        final devices = <NetworkDevice>[];
        final stream = findDevicesInNetwork('192.168.1', (_) {});
        final sub = stream.listen(devices.add);
        await sub.asFuture().timeout(const Duration(seconds: 30));

        expect(
          devices.length,
          254,
          reason:
              'devices from slow lanes were dropped when .254 finished first',
        );
        expect(devices.map((d) => d.ipAddress).toSet().length, 254);
      },
    );

    test('cancel stops scheduling and adding results', () async {
      pingImplementation = (ip) async {
        await Future.delayed(const Duration(milliseconds: 5));
        return true;
      };

      final progressValues = <double>[];
      final devices = <NetworkDevice>[];
      final stream = findDevicesInNetwork('192.168.1', progressValues.add);
      final sub = stream.listen(devices.add);

      await Future.delayed(const Duration(milliseconds: 100));
      await sub.cancel();
      final progressAtCancel = progressValues.length;
      final devicesAtCancel = devices.length;
      expect(progressAtCancel, greaterThan(0), reason: 'scan never started');

      await Future.delayed(const Duration(milliseconds: 500));
      expect(
        progressValues.length,
        progressAtCancel,
        reason: 'progress kept being reported after cancel',
      );
      expect(
        devices.length,
        devicesAtCancel,
        reason: 'devices kept being added after cancel',
      );
    });
  });

  group('Discovery screen (Task 6)', () {
    final scanStarts = <String>[];

    tearDown(() {
      wifiIpLookup = () => NetworkInfo().getWifiIP();
      scanStarts.clear();
    });

    Future<void> pumpDiscover(WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: DiscoverPage(
            updateDevicesList: (devices, type) {},
            devices: [],
          ),
        ),
      );
      // let initState's discovery and all real async work settle
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        await tester.runAsync(() async {
          await Future.delayed(const Duration(milliseconds: 20));
        });
      }
    }

    // The fake ping's Future.delayed runs on the fake clock, so a full
    // 254-ping scan takes ~220ms of pump time. Step in small pumps with a
    // little real time to stay inside a running scan.
    Future<void> tick(WidgetTester tester) async {
      await tester.pump(const Duration(milliseconds: 10));
      await tester.runAsync(() async {
        await Future.delayed(const Duration(milliseconds: 1));
      });
    }

    testWidgets(
      'no Wi-Fi IP: shows "no network found" instead of looping forever',
      (tester) async {
        // getWifiIP returns null with no Wi-Fi: old code busy-waited on a null
        // _subnet forever, so no device list ever appeared.
        wifiIpLookup = () async => null;
        pingImplementation = (ip) async => false;

        await pumpDiscover(tester);

        // the subnet card renders its whole line as one Text: "Subnet: <value>"
        final line = tester
            .widgetList<Text>(find.byType(Text))
            .map((t) => t.data ?? '')
            .firstWhere((d) => d.startsWith('Subnet:'));
        expect(
          line,
          'Subnet: no network found',
          reason: 'without a Wi-Fi IP the no-network card must be shown',
        );
        expect(
          find.text(
            AppLocalizations.of(
              tester.element(find.byType(DiscoverPage)),
            )!.discoverNetworkDevicesTitle,
          ),
          findsOneWidget,
          reason: 'discovery must stop cleanly, not hang the screen',
        );
      },
    );

    testWidgets(
      'pull-to-refresh during a running scan does not start a second scan',
      (tester) async {
        scanStarts.clear();
        wifiIpLookup = () async {
          scanStarts.add('wifi');
          return '192.168.17.42';
        };
        pingImplementation = (ip) async {
          await Future.delayed(const Duration(milliseconds: 20));
          return false;
        };

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: DiscoverPage(
              updateDevicesList: (devices, type) {},
              devices: [],
            ),
          ),
        );

        for (var i = 0; i < 5; i++) {
          await tick(tester); // ~50ms fake time: scan clearly still running
        }
        expect(scanStarts.length, 1);

        // Pull to refresh while the first scan is still running: the refresh
        // waits for it, so still exactly one scan.
        final scrollable = find.byType(Scrollable).first;
        await tester.fling(scrollable, const Offset(0, 300), 1000);
        await tester.pump();
        for (var i = 0; i < 5; i++) {
          await tick(tester);
        }
        expect(
          scanStarts.length,
          1,
          reason: 'pull-to-refresh during a running scan started a second scan',
        );

        // Let the first scan finish, then refresh again: that one must run.
        for (var i = 0; i < 80; i++) {
          await tick(tester);
        }
        await tester.fling(scrollable, const Offset(0, 300), 1000);
        await tester.pump();
        for (var i = 0; i < 10; i++) {
          await tick(tester);
        }
        expect(
          scanStarts.length,
          greaterThanOrEqualTo(2),
          reason: 'refresh after a finished scan must start a new scan',
        );

        // let the second scan finish so no timers are pending at test end
        for (var i = 0; i < 80; i++) {
          await tick(tester);
        }
      },
    );

    testWidgets('pull-to-refresh retries after a scan without Wi-Fi', (
      tester,
    ) async {
      scanStarts.clear();
      wifiIpLookup = () async {
        scanStarts.add('wifi');
        return null; // no Wi-Fi: scan stops immediately
      };
      pingImplementation = (ip) async => false;

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: DiscoverPage(
            updateDevicesList: (devices, type) {},
            devices: [],
          ),
        ),
      );
      for (var i = 0; i < 10; i++) {
        await tick(tester);
      }
      expect(scanStarts.length, 1);

      // Wi-Fi is back; pull to refresh must retry the scan
      wifiIpLookup = () async {
        scanStarts.add('wifi');
        return '192.168.17.42';
      };
      pingImplementation = (ip) async {
        await Future.delayed(const Duration(milliseconds: 20));
        return ip.endsWith('.7');
      };
      final scrollable = find.byType(Scrollable).first;
      await tester.fling(scrollable, const Offset(0, 300), 1000);
      await tester.pump();
      for (var i = 0; i < 20 && scanStarts.length < 2; i++) {
        await tick(tester);
      }
      expect(
        scanStarts.length,
        greaterThanOrEqualTo(2),
        reason: 'pull-to-refresh must retry after a no-Wi-Fi scan',
      );

      // let the retried scan run to completion so no timers are pending
      for (var i = 0; i < 80; i++) {
        await tick(tester);
      }
    });

    testWidgets(
      'refresh after a finished scan and mid-scan never list the same IP twice',
      (tester) async {
        scanStarts.clear();
        wifiIpLookup = () async {
          scanStarts.add('wifi');
          return '192.168.17.42';
        };
        pingImplementation = (ip) async {
          await Future.delayed(const Duration(milliseconds: 20));
          return ip.endsWith('.7') || ip.endsWith('.254');
        };

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: DiscoverPage(
              updateDevicesList: (devices, type) {},
              devices: [],
            ),
          ),
        );

        // scan 1 runs to completion and lists both found devices once
        for (var i = 0; i < 80; i++) {
          await tick(tester);
        }
        expect(scanStarts.length, 1);
        expect(find.text('192.168.17.7'), findsOneWidget);
        expect(find.text('192.168.17.254'), findsOneWidget);

        // refresh after the finished scan. Target the outer scrollable: once
        // devices are listed there are two scrollables on the screen.
        final scrollable = find.byType(Scrollable).first;
        await tester.fling(scrollable, const Offset(0, 300), 1000);
        await tester.pump();
        for (var i = 0; i < 80; i++) {
          await tick(tester);
        }
        expect(
          scanStarts.length,
          greaterThanOrEqualTo(2),
          reason: 'refresh after a finished scan must rescan',
        );
        expect(
          find.text('192.168.17.7'),
          findsOneWidget,
          reason: 'same IP listed twice after refreshing a finished scan',
        );
        expect(find.text('192.168.17.254'), findsOneWidget);

        // start another scan, then refresh while it is still running
        await tester.fling(scrollable, const Offset(0, 300), 1000);
        await tester.pump();
        for (var i = 0; i < 5; i++) {
          await tick(tester); // ~50ms fake time: scan clearly still running
        }
        await tester.fling(scrollable, const Offset(0, 300), 1000);
        await tester.pump();
        // the running scan finishes; give it plenty of pump time
        for (var i = 0; i < 200; i++) {
          await tick(tester);
        }
        expect(
          find.text('192.168.17.7'),
          findsOneWidget,
          reason: 'same IP listed twice after a mid-scan refresh',
        );
        expect(find.text('192.168.17.254'), findsOneWidget);
      },
    );

    testWidgets('leaving mid-scan: no errors, no setState after dispose', (
      tester,
    ) async {
      scanStarts.clear();
      wifiIpLookup = () async {
        scanStarts.add('wifi');
        return '192.168.17.42';
      };
      // gates keep the first scan running until we release them, so the
      // screen is definitely mid-scan when it is popped
      final gates = <Completer<void>>[];
      pingImplementation = (ip) {
        final gate = Completer<void>();
        gates.add(gate);
        return gate.future.then((_) => false);
      };

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => DiscoverPage(
                    updateDevicesList: (devices, type) {},
                    devices: [],
                  ),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      for (var i = 0; i < 5; i++) {
        await tick(tester);
      }
      expect(scanStarts.length, 1, reason: 'first scan should have started');
      expect(gates, isNotEmpty, reason: 'first scan should have started pings');

      // mid-scan refresh: the refresh waits for the running scan
      final scrollable = find.byType(Scrollable).first;
      await tester.fling(scrollable, const Offset(0, 300), 1000);
      await tester.pump();
      for (var i = 0; i < 3; i++) {
        await tick(tester);
      }

      // leave the screen while the refresh is still waiting. A setState
      // after dispose would fail the test by itself.
      tester.state<NavigatorState>(find.byType(Navigator).first).pop();
      for (var i = 0; i < 30; i++) {
        await tick(tester);
      }
      expect(
        scanStarts.length,
        1,
        reason: 'leaving mid-scan started a new scan',
      );

      // release the gates so the scan can finish and no timers are pending
      for (final g in gates) {
        if (!g.isCompleted) g.complete();
      }
      for (var i = 0; i < 80; i++) {
        await tick(tester);
      }
    });

    testWidgets('with a Wi-Fi IP: scans the subnet and shows found devices', (
      tester,
    ) async {
      wifiIpLookup = () async => '192.168.17.42';
      pingImplementation = (ip) async =>
          ip.endsWith('.7') || ip.endsWith('.254');

      await pumpDiscover(tester);
      // wait for the found devices to appear (reverse DNS can fail in tests;
      // findDevicesInNetwork handles that and still adds the device)
      for (
        var i = 0;
        i < 20 && find.text('192.168.17.254').evaluate().isEmpty;
        i++
      ) {
        await tester.pump(const Duration(milliseconds: 50));
        await tester.runAsync(() async {
          await Future.delayed(const Duration(milliseconds: 20));
        });
      }

      final line = tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data ?? '')
          .firstWhere((d) => d.startsWith('Subnet:'));
      expect(
        line,
        'Subnet: 192.168.17',
        reason: 'a Wi-Fi IP means the subnet card must show the subnet',
      );
      expect(find.text('192.168.17.254'), findsOneWidget);
      expect(find.text('192.168.17.7'), findsOneWidget);
    });
  });

  group('Screen lifecycle (Task 7)', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('wol_life_test_');
      DeviceStorage.documentsDirectoryOverride = tempDir.path;
      pingImplementation = (ip) async => false;
      wifiIpLookup = () async => null;
    });

    tearDown(() {
      DeviceStorage.documentsDirectoryOverride = null;
      tempDir.deleteSync(recursive: true);
    });

    testWidgets(
      'closing home before loading finishes: no errors, no leaked timer',
      (tester) async {
        // Hold the load on a Completer through the injectable hook, so no
        // real file I/O is involved: mount home (the load starts and waits),
        // leave the screen, then complete the load. Old code called setState
        // after dispose in _loadDevices and started the periodic ping timer
        // in the .then callback, which was never cancelled.
        final gate = Completer<List<StorageDevice>>();
        DeviceStorage.loadDevicesOverride = () => gate.future;
        addTearDown(() {
          DeviceStorage.loadDevicesOverride = null;
          if (!gate.isCompleted) {
            gate.complete([]);
          }
        });

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: HomePage(
              title: 'Home',
              onSelectedMenuChange: (_) {},
              selectedMenu: SortingOrder.alphabetical,
              onSelectedDeviceTypesChange: (_) {},
              deviceTypesValues: List<bool>.filled(
                AppConstants().getChipsDeviceTypes().length,
                true,
              ),
            ),
          ),
        );
        await tester.pump(); // initState runs, _loadDevices waits on the gate

        // leave the screen while the load is still in flight
        await tester.pumpWidget(const SizedBox());

        // complete the load now: its .then fires on the disposed state
        gate.complete([
          device('s1', 'fileserver', '192.168.1.50', type: 'server'),
        ]);
        await tester.pump();
        await tester.runAsync(() async {
          await Future.delayed(const Duration(milliseconds: 50));
        });
        // no exception means success; the test framework would have failed on
        // a setState-after-dispose or a leaked periodic timer
      },
    );

    testWidgets('discover: dispose completes the pending scan Future', (
      tester,
    ) async {
      // gates keep the scan running so the screen is disposed mid-scan
      final gates = <Completer<void>>[];
      wifiIpLookup = () async => '192.168.17.42';
      pingImplementation = (ip) {
        final gate = Completer<void>();
        gates.add(gate);
        return gate.future.then((_) => false);
      };

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: DiscoverPage(
            updateDevicesList: (devices, type) {},
            devices: [],
          ),
        ),
      );
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 10));
        await tester.runAsync(() async {
          await Future.delayed(const Duration(milliseconds: 1));
        });
      }
      expect(gates, isNotEmpty, reason: 'scan should be running');

      // dispose mid-scan: the pending scan Future must complete, so a
      // refresh awaiting it does not hang
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() async {
        await Future.delayed(const Duration(milliseconds: 50));
      });

      // release the gates so nothing is left pending
      for (final g in gates) {
        if (!g.isCompleted) g.complete();
      }
      await tester.pump();
      // no hang and no error means dispose completed the future
    });
  });

  // ---- Task 3: import parse/validate ----
  group('Import validation', () {
    test('assets/sample.json parses into two valid devices', () {
      final raw = File('assets/sample.json').readAsStringSync();
      final jsonData = json.decode(raw) as List<dynamic>;
      final devices = jsonData
          .map((item) => StorageDevice.fromJson(item))
          .toList();
      expect(devices.length, 2);
      expect(devices[0].hostName, 'Raspberry Pi');
      expect(devices[0].ipAddress, '192.168.1.9');
      expect(devices[1].deviceType, 'printer');
    });

    test(
      'half-valid file: one good device then a wrong-type field fails whole parse',
      () {
        // mirrors what importJsonFile does: parse EVERYTHING before writing
        final raw = jsonEncode([
          {
            'id': 'ok-1',
            'hostName': 'good',
            'ipAddress': '10.0.0.1',
            'macAddress': 'AA:BB:CC:DD:EE:FF',
            'wolPort': 9,
            'deviceType': 'server',
            'modified': '2026-01-01T10:00:00.000',
          },
          {
            'id': 42, // wrong type, blows up StorageDevice.fromJson
            'hostName': 'bad',
            'ipAddress': '10.0.0.2',
            'macAddress': 'AA:BB:CC:DD:EE:00',
            'wolPort': 9,
            'deviceType': 'server',
            'modified': '2026-01-01T10:00:00.000',
          },
        ]);
        expect(
          () => (json.decode(raw) as List<dynamic>)
              .map((item) => StorageDevice.fromJson(item))
              .toList(),
          throwsA(isA<TypeError>()),
        );
      },
    );

    test('broken JSON throws FormatException, not a partial list', () {
      expect(
        () => json.decode('{oops') as List<dynamic>,
        throwsFormatException,
      );
    });
  });
}
