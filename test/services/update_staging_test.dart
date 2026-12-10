import 'dart:convert';
import 'dart:io';

import 'package:alex/services/update_service.dart';
import 'package:crypto/crypto.dart';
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
    expect(dir.listSync().whereType<File>().where((f) => f.path.endsWith('.apk')),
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
}
