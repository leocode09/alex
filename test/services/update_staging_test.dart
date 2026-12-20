import 'dart:convert';
import 'dart:io';

import 'package:alex/services/update_service.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _hash(List<int> bytes) =>
    base64Url.encode(sha256.convert(bytes).bytes).replaceAll('=', '');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  final apk = utf8.encode('pretend this is an APK');

  String manifest(String version, {String? hash}) => jsonEncode({
        'id': 'release-$version',
        'version': version,
        'platforms': {
          'android': {
            'launchAsset': {
              'url': 'https://updates.test/alex-$version.apk',
              'hash': hash ?? _hash(apk),
              'key': 'k$version',
            },
          },
        },
      });

  UpdateService service({
    required String current,
    required String manifestBody,
    List<int>? apkBytes,
    List<String>? requests,
  }) {
    return UpdateService.forTesting(
      updatesDir: () async => dir,
      currentVersion: () async => current,
      httpClient: () => MockClient((request) async {
        requests?.add(request.url.toString());
        if (request.url.path.endsWith('.apk')) {
          return http.Response.bytes(apkBytes ?? apk, 200);
        }
        return http.Response(manifestBody, 200);
      }),
    );
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    dir = await Directory.systemTemp.createTemp('alex_update_test');
  });

  tearDown(() async {
    if (dir.existsSync()) await dir.delete(recursive: true);
  });

  test('a newer build downloads in the background and is staged', () async {
    final s = service(current: '1.0.0', manifestBody: manifest('1.1.0'));
    final result = await s.checkForUpdate();
    expect(result.status, UpdateCheckStatus.downloading);
    expect(result.version, '1.1.0');

    await s.pendingDownload;
    expect(s.ready.value?.version, '1.1.0');
    expect(File(s.ready.value!.filePath).readAsBytesSync(), apk);
    final meta = jsonDecode(File('${dir.path}/staged.json').readAsStringSync())
        as Map<String, dynamic>;
    expect(meta['version'], '1.1.0');
    expect(meta['size'], apk.length);
    expect(s.activity.value.phase, UpdatePhase.idle);
  });

  test('a staged build is restored after a restart without downloading',
      () async {
    final first = service(current: '1.0.0', manifestBody: manifest('1.1.0'));
    await first.checkForUpdate();
    await first.pendingDownload;

    final requests = <String>[];
    final second = service(
      current: '1.0.0',
      manifestBody: manifest('1.1.0'),
      requests: requests,
    );
    final result = await second.checkForUpdate();
    expect(result.status, UpdateCheckStatus.updateReady);
    expect(second.ready.value?.version, '1.1.0');
    expect(requests.where((u) => u.endsWith('.apk')), isEmpty);
  });

  test('a download that fails the hash check is discarded', () async {
    final s = service(
      current: '1.0.0',
      manifestBody: manifest('1.1.0'),
      apkBytes: utf8.encode('tampered'),
    );
    await s.checkForUpdate();
    await s.pendingDownload;
    expect(s.ready.value, isNull);
    expect(s.activity.value.phase, UpdatePhase.failed);
    expect(
        dir.listSync().whereType<File>().where((f) => f.path.endsWith('.apk')),
        isEmpty);
  });

  test('a failed newer download keeps the older staged build', () async {
    final first = service(current: '1.0.0', manifestBody: manifest('1.1.0'));
    await first.checkForUpdate();
    await first.pendingDownload;

    final s = service(
      current: '1.0.0',
      manifestBody: manifest('1.2.0'),
      apkBytes: utf8.encode('tampered'),
    );
    await s.checkForUpdate();
    await s.pendingDownload;
    expect(s.ready.value?.version, '1.1.0');
    expect(File(s.ready.value!.filePath).existsSync(), isTrue);
  });

  test('up to date clears staged files', () async {
    final first = service(current: '1.0.0', manifestBody: manifest('1.1.0'));
    await first.checkForUpdate();
    await first.pendingDownload;

    final s = service(current: '1.1.0', manifestBody: manifest('1.1.0'));
    final result = await s.checkForUpdate();
    expect(result.status, UpdateCheckStatus.upToDate);
    expect(s.ready.value, isNull);
    expect(dir.listSync(), isEmpty);
  });

  test('an invalid manifest is an error, not "up to date"', () async {
    final s = service(current: '1.0.0', manifestBody: '{"version": "2.0.0"}');
    final result = await s.checkForUpdate();
    expect(result.status, UpdateCheckStatus.error);
    expect(result.errorMessage, contains('invalid manifest'));
    expect(s.activity.value.phase, UpdatePhase.idle);
  });

  group('installs by itself', () {
    const channel = MethodChannel('alex/installer');
    late List<Map<Object?, Object?>> installs;
    late bool silent;

    setUp(() {
      installs = [];
      silent = true;
      UpdateService.autoInstallAfter = const Duration(milliseconds: 10);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'canInstallSilently':
            return silent;
          case 'install':
            installs.add(call.arguments as Map<Object?, Object?>);
            return 'committed';
        }
        return null;
      });
    });

    tearDown(() {
      UpdateService.autoInstallAfter = const Duration(seconds: 5);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    Future<UpdateService> started() async {
      final s = service(current: '1.0.0', manifestBody: manifest('1.1.0'));
      addTearDown(s.debugStop);
      await s.start();
      await s.pendingDownload;
      expect(s.ready.value?.version, '1.1.0');
      return s;
    }

    Future<void> wait() =>
        Future<void>.delayed(const Duration(milliseconds: 60));

    test('a ready build installs once the app is left', () async {
      final s = await started();
      expect(s.silentInstall.value, isTrue);
      expect(installs, isEmpty);

      s.debugLifecycle(AppLifecycleState.paused);
      await wait();
      expect(installs, hasLength(1));
      expect(installs.single['silentOnly'], isTrue);
      expect(installs.single['path'], s.ready.value!.filePath);
      expect(s.installing.value, isTrue);
    });

    test('coming back at once keeps the app running', () async {
      final s = await started();
      s.debugLifecycle(AppLifecycleState.paused);
      s.debugLifecycle(AppLifecycleState.resumed);
      await wait();
      expect(installs, isEmpty);
    });

    test('when Android wants a confirmation, the banner offers it instead',
        () async {
      final s = await started();
      s.debugLifecycle(AppLifecycleState.paused);
      await wait();
      await s.debugInstallStatus(-1);
      expect(s.installing.value, isFalse);
      expect(s.silentInstall.value, isFalse);

      // Not retried on every trip to the background.
      s.debugLifecycle(AppLifecycleState.resumed);
      silent = true;
      await wait();
      s.debugLifecycle(AppLifecycleState.paused);
      await wait();
      expect(installs, hasLength(1));
    });

    test('Android before 12 waits for Install', () async {
      silent = false;
      final s = await started();
      s.debugLifecycle(AppLifecycleState.paused);
      await wait();
      expect(installs, isEmpty);
    });
  });
}
