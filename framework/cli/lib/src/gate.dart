import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'elixir.dart';
import 'failure.dart';
import 'features.dart';
import 'lab.dart';
import 'manifest.dart';

const defaultApiPrefixes = [
  '/api/',
  '/account/',
  '/agent/',
  '/webhooks/',
  '/c/',
  '/f/',
];

const _ignoredDirs = {
  '.git',
  '.dart_tool',
  '.astro',
  'build',
  'dist',
  'node_modules',
  '_build',
  'deps',
};

final _dartHttpCall = RegExp(
  r'''\.\s*(get|post|put|patch|delete)\s*(?:<[^>]+>)?\s*\(\s*(?:Uri\.parse\s*\(\s*)?(['"])([^'"]+)\2''',
  caseSensitive: false,
);

final _webFetchCall = RegExp(
  r'''\bfetch\s*\(\s*(?:`([^`]*)`|'([^']*)'|"([^"]*)")(?:\s*,\s*\{([\s\S]{0,240}?)\})?''',
);

final _fetchMethod = RegExp(
  r'''\bmethod\s*:\s*['"]([A-Za-z]+)['"]''',
  caseSensitive: false,
);

/// A single HTTP route declared by the compiled backend (`contract_manifest.json`).
final class BackendRoute {
  BackendRoute({
    required this.method,
    required this.path,
    this.auth,
    this.source,
  });

  final String method;
  final String path;
  final String? auth;
  final String? source;

  List<String> get segments => _splitSegments(path);

  bool matchesPath(String candidatePath) {
    final pattern = segments;
    final actual = _splitSegments(candidatePath);
    for (var i = 0; i < pattern.length; i++) {
      final seg = pattern[i];
      if (seg.startsWith('*')) {
        return actual.length >= i;
      }
      if (i >= actual.length) {
        return false;
      }
      if (_isParam(seg) || _isParam(actual[i])) {
        continue;
      }
      if (seg != actual[i]) {
        return false;
      }
    }
    return actual.length == pattern.length;
  }

  bool matchesMethod(String candidateMethod) {
    final upper = candidateMethod.toUpperCase();
    return method == 'ANY' || method == upper;
  }
}

/// An HTTP call discovered in a frontend Dart/TypeScript/JS/Astro source file.
final class FrontendCall {
  const FrontendCall({
    required this.file,
    required this.line,
    required this.method,
    required this.rawPath,
    required this.normalizedPath,
  });

  final String file;
  final int line;
  final String method;
  final String rawPath;
  final String normalizedPath;
}

/// Parses `routes` from a decoded `contract_manifest.json` object.
List<BackendRoute> parseManifestRoutes(Map<String, Object?> manifest) {
  final raw = manifest['routes'];
  if (raw is! List) {
    throw const ManaFailure('Invalid contract_manifest.json: missing routes');
  }
  return [
    for (final item in raw)
      if (item is Map)
        BackendRoute(
          method: '${item['method'] ?? 'ANY'}'.toUpperCase(),
          path: '${item['path'] ?? ''}',
          auth: item['auth'] as String?,
          source: item['source'] as String?,
        ),
  ];
}

/// Scans hand-written frontend source files under [frontends] for HTTP calls
/// matching [apiPrefixes] and cross-checks each against [routes].
Map<String, Object?> checkFrontendRoutes(
  String root,
  Iterable<String> frontends,
  List<BackendRoute> routes, {
  List<String> apiPrefixes = defaultApiPrefixes,
}) {
  final calls = <FrontendCall>[];
  final findings = <Map<String, Object?>>[];
  final scannedFiles = <String>{};

  for (final frontend in frontends) {
    if (_isGeneratedApiPackage(frontend)) {
      continue;
    }
    final dir = Directory(p.join(root, frontend));
    if (!dir.existsSync()) {
      continue;
    }
    for (final file in _frontendSourceFiles(dir)) {
      final relative = p.relative(file.path, from: root);
      if (!scannedFiles.add(relative)) {
        continue;
      }
      final content = file.readAsStringSync();
      final extracted = file.path.endsWith('.dart')
          ? _extractDartCalls(relative, content, apiPrefixes)
          : _extractWebCalls(relative, content, apiPrefixes);
      calls.addAll(extracted);
    }
  }

  for (final call in calls) {
    final pathMatches = [
      for (final route in routes)
        if (route.matchesPath(call.normalizedPath)) route,
    ];
    if (pathMatches.isEmpty) {
      findings.add({
        'judge': 'frontend_routes',
        'severity': 'error',
        'code': 'unknown_backend_route',
        'location': '${call.file}:${call.line}',
        'message':
            '${call.method} ${call.normalizedPath} (from ${call.rawPath}) does not match any backend route in contract_manifest.json',
      });
    } else if (!pathMatches.any((r) => r.matchesMethod(call.method))) {
      final allowed = (pathMatches.map((r) => r.method).toSet().toList()
        ..sort());
      findings.add({
        'judge': 'frontend_routes',
        'severity': 'error',
        'code': 'route_method_mismatch',
        'location': '${call.file}:${call.line}',
        'message':
            '${call.method} ${call.normalizedPath} is not allowed (backend declares: ${allowed.join(', ')})',
      });
    }
  }

  return {
    'status': findings.isEmpty ? 'passed' : 'failed',
    'filesScanned': scannedFiles.length,
    'callsChecked': calls.length,
    'findings': findings,
  };
}

/// Runs the hybrid `mana gate`: `mix mana.gate` + frontend route cross-check +
/// `mana features check` (when `features.toml` exists).
Future<Map<String, Object?>> runGate(
  String root, {
  String? manifestPath,
  bool skipElixir = false,
  bool skipFeatures = false,
  bool checkMigrations = false,
  bool sqlExplain = true,
}) async {
  final products = productPaths(root, validate(readManifest(root)));
  final backends = {for (final product in products) ?product.backend};
  final frontends = [for (final product in products) ...product.frontend];

  final findings = <Map<String, Object?>>[];
  final stages = <String, Object?>{};
  String? resolvedManifest = manifestPath != null
      ? (p.isAbsolute(manifestPath) ? manifestPath : p.join(root, manifestPath))
      : null;

  if (!skipElixir) {
    if (backends.length != 1) {
      throw ManaFailure(
        'mana gate needs exactly one backend in mana.toml; found ${backends.length}',
      );
    }
    final backend = backends.single;
    resolvedManifest ??= p.join(
      root,
      backend,
      '_build',
      'mana-contract-manifest.json',
    );
    final relManifest = p.relative(
      resolvedManifest,
      from: p.join(root, backend),
    );
    final args = [
      'mana.gate',
      '--manifest',
      relManifest,
      if (checkMigrations) '--check-migrations',
      if (!sqlExplain) '--no-sql-explain',
    ];
    try {
      await _runMix(root, backend, args);
      stages['elixir'] = {'status': 'passed', 'manifest': relManifest};
    } on ManaFailure catch (error) {
      stages['elixir'] = {'status': 'failed', 'reason': error.message};
      findings.add({
        'judge': 'elixir_gate',
        'severity': 'error',
        'code': 'mix_mana_gate_failed',
        'location': backend,
        'message': error.message,
      });
    }
  }

  if (resolvedManifest != null && File(resolvedManifest).existsSync()) {
    final decoded =
        jsonDecode(File(resolvedManifest).readAsStringSync())
            as Map<String, Object?>;
    final routes = parseManifestRoutes(decoded);
    final frontendCheck = checkFrontendRoutes(root, frontends, routes);
    stages['frontend_routes'] = {
      'status': frontendCheck['status'],
      'filesScanned': frontendCheck['filesScanned'],
      'callsChecked': frontendCheck['callsChecked'],
      'findings': (frontendCheck['findings']! as List).length,
    };
    findings.addAll(
      (frontendCheck['findings']! as List).cast<Map<String, Object?>>(),
    );
  } else if (skipElixir) {
    throw const ManaFailure(
      'mana gate --skip-elixir requires --manifest <contract_manifest.json>',
    );
  }

  if (!skipFeatures && File(p.join(root, 'features.toml')).existsSync()) {
    final featureResult = FeatureMap.load(root).check();
    final passed = featureResult['status'] == 'passed';
    stages['features'] = {
      'status': featureResult['status'],
      'features': featureResult['features'],
      'files': featureResult['files'],
    };
    if (!passed) {
      for (final path in (featureResult['unowned']! as List)) {
        findings.add({
          'judge': 'features',
          'severity': 'error',
          'code': 'unowned_file',
          'location': '$path',
          'message': 'File has no owner in features.toml: $path',
        });
      }
      for (final stale in (featureResult['stalePaths']! as List)) {
        findings.add({
          'judge': 'features',
          'severity': 'error',
          'code': 'stale_feature_path',
          'location': 'features.toml',
          'message': 'Feature path matches no file: $stale',
        });
      }
      for (final ref in (featureResult['staleMoments']! as List)) {
        findings.add({
          'judge': 'features',
          'severity': 'error',
          'code': 'unknown_moment',
          'location': 'features.toml',
          'message': 'Feature cites unknown moment: $ref',
        });
      }
    }
  }

  return {
    'status': findings.isEmpty ? 'passed' : 'failed',
    'stages': stages,
    'findings': findings,
  };
}

String formatGateReport(Map<String, Object?> report) {
  final status = '${report['status']}'.toUpperCase();
  final findings = (report['findings']! as List).cast<Map<String, Object?>>();
  final stages = (report['stages']! as Map).cast<String, Object?>();
  final stageLine = [
    for (final MapEntry(:key, :value) in stages.entries)
      '$key=${(value! as Map)['status']}',
  ].join(' · ');
  return [
    'Mana Gate $status${stageLine.isEmpty ? '' : ' · $stageLine'} · ${findings.length} finding(s)',
    for (final f in findings)
      '  [${f['judge']}] ${f['code']} (${f['location']}): ${f['message']}',
  ].join('\n');
}

Future<void> _runMix(String root, String backend, List<String> args) async {
  bool given(String key) => Platform.environment[key]?.isNotEmpty ?? false;
  if (given('MANA_LAB_POSTGRES') || given('MANA_MOMENTS_INSTANCE')) {
    await lab(root, ['mix', ...args], backend: backend);
  } else {
    final postgres = Platform.environment['MANA_TEST_POSTGRES'];
    await mix(
      p.join(root, backend),
      args,
      environment: {
        for (final key in ['MIX_ENV', 'MANA_TEST_POSTGRES'])
          if (Platform.environment[key] case final value?) key: value,
      },
      hostNetwork: postgres != null,
    );
  }
}

bool _isGeneratedApiPackage(String frontend) {
  final normalized = p.normalize(frontend);
  return normalized == 'packages/api' || normalized.endsWith('/packages/api');
}

Iterable<File> _frontendSourceFiles(Directory root) sync* {
  final searchRoots = [
    Directory(p.join(root.path, 'lib')),
    Directory(p.join(root.path, 'src')),
  ];
  for (final base in searchRoots) {
    if (!base.existsSync()) {
      continue;
    }
    yield* _walkFiles(base);
  }
}

Iterable<File> _walkFiles(Directory dir) sync* {
  for (final entity in dir.listSync(followLinks: false)) {
    final name = p.basename(entity.path);
    if (entity is Directory) {
      if (_ignoredDirs.contains(name)) {
        continue;
      }
      yield* _walkFiles(entity);
    } else if (entity is File && _isCheckedSource(entity.path)) {
      yield entity;
    }
  }
}

bool _isCheckedSource(String path) {
  if (path.endsWith('.g.dart') || path.endsWith('.freezed.dart')) {
    return false;
  }
  return path.endsWith('.dart') ||
      path.endsWith('.ts') ||
      path.endsWith('.tsx') ||
      path.endsWith('.js') ||
      path.endsWith('.jsx') ||
      path.endsWith('.astro');
}

List<FrontendCall> _extractDartCalls(
  String file,
  String content,
  List<String> apiPrefixes,
) {
  final calls = <FrontendCall>[];
  for (final match in _dartHttpCall.allMatches(content)) {
    final method = match[1]!.toUpperCase();
    final raw = match[3]!;
    final normalized = _normalizeFrontendPath(raw, apiPrefixes);
    if (normalized == null) {
      continue;
    }
    calls.add(
      FrontendCall(
        file: file,
        line: _lineNumber(content, match.start),
        method: method,
        rawPath: raw,
        normalizedPath: normalized,
      ),
    );
  }
  return calls;
}

List<FrontendCall> _extractWebCalls(
  String file,
  String content,
  List<String> apiPrefixes,
) {
  final calls = <FrontendCall>[];
  for (final match in _webFetchCall.allMatches(content)) {
    final raw = match[1] ?? match[2] ?? match[3] ?? '';
    final normalized = _normalizeFrontendPath(raw, apiPrefixes);
    if (normalized == null) {
      continue;
    }
    final opts = match[4] ?? '';
    final methodMatch = _fetchMethod.firstMatch(opts);
    final method = (methodMatch?[1] ?? 'GET').toUpperCase();
    calls.add(
      FrontendCall(
        file: file,
        line: _lineNumber(content, match.start),
        method: method,
        rawPath: raw,
        normalizedPath: normalized,
      ),
    );
  }
  return calls;
}

String? _normalizeFrontendPath(String raw, List<String> apiPrefixes) {
  var path = raw.trim();
  // Strip base URL prefixes like `${apiBase}/api/...`, `$baseUrl/api/...`, or `https://host/api/...`.
  path = path.replaceFirst(RegExp(r'^https?://[^/]+'), '');
  path = path.replaceFirst(RegExp(r'^\$\{[^}]+\}(?=/)'), '');
  path = path.replaceFirst(RegExp(r'^\$[A-Za-z_][A-Za-z0-9_]*(?=/)'), '');

  final queryIndex = path.indexOf('?');
  if (queryIndex >= 0) {
    path = path.substring(0, queryIndex);
  }
  final hashIndex = path.indexOf('#');
  if (hashIndex >= 0) {
    path = path.substring(0, hashIndex);
  }
  if (!apiPrefixes.any((prefix) => path.startsWith(prefix))) {
    return null;
  }
  // Replace Dart/JS template interpolations (`${expr}` or `$var`) with `:param`.
  path = path.replaceAll(RegExp(r'\$\{[^}]+\}'), ':param');
  path = path.replaceAll(RegExp(r'\$[A-Za-z_][A-Za-z0-9_]*'), ':param');
  return '/${_splitSegments(path).join('/')}';
}

List<String> _splitSegments(String path) => [
  for (final segment in path.split('/'))
    if (segment.isNotEmpty) segment,
];

bool _isParam(String segment) =>
    segment.startsWith(':') ||
    (segment.startsWith('{') && segment.endsWith('}'));

int _lineNumber(String text, int offset) {
  var line = 1;
  for (var i = 0; i < offset && i < text.length; i++) {
    if (text.codeUnitAt(i) == 10) {
      line++;
    }
  }
  return line;
}
