import 'dart:convert';
import 'dart:io';

import 'package:mana/mana.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('mana_gate_test_');
  });

  tearDown(() {
    if (temp.existsSync()) {
      temp.deleteSync(recursive: true);
    }
  });

  test('passes when Dart and Web HTTP calls match contract_manifest.json', () {
    final appLib = Directory(p.join(temp.path, 'apps/caseiro/lib'))
      ..createSync(recursive: true);
    File(p.join(appLib.path, 'billing.dart')).writeAsStringSync(r'''
class BillingClient {
  Future<void> check(dynamic dio, String orderId) async {
    await dio.get('/api/billing/stripe/save-offer');
    await dio.post('/api/orders/$orderId/cancel');
    await dio.patch('/api/orders/${orderId}/notes?lang=pt');
    // Internal Flutter navigation should be ignored.
    router.go('/settings');
  }
}
''');

    final webSrc = Directory(p.join(temp.path, 'apps/website/src'))
      ..createSync(recursive: true);
    File(p.join(webSrc.path, 'catalog.ts')).writeAsStringSync(r'''
export async function loadCatalog(apiBase: string, slug: string) {
  await fetch(`${apiBase}/api/public/catalog/${slug}`);
  await fetch('/account/login', { method: 'POST' });
}
''');

    final routes = parseManifestRoutes({
      'version': 1,
      'routes': [
        {'method': 'GET', 'path': '/api/billing/stripe/save-offer'},
        {'method': 'POST', 'path': '/api/orders/:id/cancel'},
        {'method': 'PATCH', 'path': '/api/orders/:id/notes'},
        {'method': 'GET', 'path': '/api/public/catalog/:slug'},
        {'method': 'POST', 'path': '/account/login'},
      ],
    });

    final result = checkFrontendRoutes(temp.path, [
      'apps/caseiro',
      'apps/website',
    ], routes);

    expect(result['status'], 'passed');
    expect(result['callsChecked'], 5);
    expect(result['findings'], isEmpty);
  });

  test('flags typos and HTTP method mismatches across Flutter and Web', () {
    final appLib = Directory(p.join(temp.path, 'apps/caseiro/lib'))
      ..createSync(recursive: true);
    File(p.join(appLib.path, 'billing.dart')).writeAsStringSync('''
Future<void> bad(dynamic dio) async {
  await dio.get('/api/billing/stripe/save-ofer');
  await dio.delete('/api/billing/stripe/save-offer');
}
''');

    final routes = parseManifestRoutes({
      'version': 1,
      'routes': [
        {'method': 'GET', 'path': '/api/billing/stripe/save-offer'},
      ],
    });

    final result = checkFrontendRoutes(temp.path, ['apps/caseiro'], routes);
    expect(result['status'], 'failed');
    final findings = (result['findings']! as List).cast<Map<String, Object?>>();
    expect(
      findings.map((f) => f['code']).toList(),
      containsAll(['unknown_backend_route', 'route_method_mismatch']),
    );
  });

  test('runGate --skip-elixir validates manifest and formats report', () async {
    Directory(p.join(temp.path, 'backend')).createSync(recursive: true);
    final appLib = Directory(p.join(temp.path, 'app/lib'))
      ..createSync(recursive: true);
    File(p.join(appLib.path, 'client.dart')).writeAsStringSync('''
Future<void> fetchOffer(dynamic dio) => dio.get('/api/billing/stripe/save-offer');
''');
    File(p.join(temp.path, 'mana.toml')).writeAsStringSync('''
version = 1

[products.main]
backend = "backend"
frontend = "app"
''');
    final manifest = File(p.join(temp.path, 'manifest.json'))
      ..writeAsStringSync(
        jsonEncode({
          'version': 1,
          'routes': [
            {'method': 'GET', 'path': '/api/billing/stripe/save-offer'},
          ],
        }),
      );

    final report = await runGate(
      temp.path,
      manifestPath: manifest.path,
      skipElixir: true,
    );

    expect(report['status'], 'passed');
    expect(formatGateReport(report), contains('Mana Gate PASSED'));
  });
}
