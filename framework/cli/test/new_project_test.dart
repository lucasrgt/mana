import 'dart:io';

import 'package:mana/mana.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test('a new project needs a valid name and an empty folder', () async {
    final parent = Directory.systemTemp.createTempSync('mana-new-');
    addTearDown(() => parent.deleteSync(recursive: true));

    expect(
      () => newProject(p.join(parent.path, 'Bad-Name')),
      throwsA(isA<ManaFailure>()),
    );
    final taken = Directory(p.join(parent.path, 'taken'))..createSync();
    File(p.join(taken.path, 'keep')).writeAsStringSync('');
    expect(() => newProject(taken.path), throwsA(isA<ManaFailure>()));
  });

  test('the template names the project everywhere it must', () {
    final template = Directory(p.join(frameworkRoot(), 'cli/templates/new'));
    final files = template.listSync(recursive: true).whereType<File>().toList();
    expect(
      files.map((f) => p.relative(f.path, from: template.path)),
      contains('mana.toml'),
    );
    final text = [for (final file in files) file.readAsStringSync()].join('\n');
    expect(text, contains('__Name__.Moments.App'));
    expect(text, contains('"name": "__dash__-api"'));
  });

  test('the backend-only template replaces every file that names the app', () {
    final templates = p.join(frameworkRoot(), 'cli/templates');
    final backend = Directory(p.join(templates, 'new_backend'));
    final files = backend.listSync(recursive: true).whereType<File>().toList();
    final paths = files.map((f) => p.relative(f.path, from: backend.path));
    expect(
      paths,
      containsAll([
        'mana.toml',
        '.gitignore',
        'README.md',
        'backend/moments/backend.json',
        'backend/lib/__name__/moments.ex',
      ]),
    );
    expect(paths.where((path) => p.isWithin('app', path)), isEmpty);
    for (final file in files) {
      final text = file.readAsStringSync();
      expect(text, isNot(contains('app/')), reason: file.path);
      expect(text, isNot(contains('flutter')), reason: file.path);
      expect(text, isNot(contains('client_roots')), reason: file.path);
      expect(text, isNot(contains('packages/api')), reason: file.path);
    }
  });

  test('product names in both templates are valid mana.toml product names', () {
    for (final template in ['new', 'new_backend']) {
      final toml = File(
        p.join(frameworkRoot(), 'cli/templates', template, 'mana.toml'),
      ).readAsStringSync();
      expect(toml, contains('[products.__dash__]'), reason: template);
      expect(toml, isNot(contains('[products.__name__]')), reason: template);
    }
  });
}
