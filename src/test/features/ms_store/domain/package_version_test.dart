import 'package:flutter_test/flutter_test.dart';
import 'package:revitool/features/ms_store/data/models/uwp/uwp_package.dart';
import 'package:revitool/features/ms_store/domain/entities/package_info.dart';
import 'package:revitool/features/ms_store/domain/entities/package_version.dart';

const String _family = 'Microsoft.WindowsCalculator_8wekyb3d8bbwe';

Matcher _isVersion(String version) =>
    isA<PackageVersion>().having((v) => v.toString(), 'version', version);

PackageInfo _package(String moniker, {bool isDependency = false}) => PackageInfo(
  id: moniker,
  isDependency: isDependency,
  uri: '',
  arch: 'x64',
  fileModel: FileModel(fileName: moniker),
);

void main() {
  group('PackageVersion', () {
    test('parses four parts', () {
      expect(PackageVersion.tryParse('11.2210.0.0'), _isVersion('11.2210.0.0'));
    });

    test('pads missing parts with zero', () {
      expect(PackageVersion.tryParse('1.2'), _isVersion('1.2.0.0'));
    });

    test('rejects text that is not a version', () {
      expect(PackageVersion.tryParse(''), isNull);
      expect(PackageVersion.tryParse('1.x.0.0'), isNull);
      expect(PackageVersion.tryParse('1.2.3.4.5'), isNull);
    });

    test('compares parts as numbers, not text', () {
      const newer = PackageVersion(1, 10, 0, 0);
      const older = PackageVersion(1, 9, 0, 0);

      expect(newer.compareTo(older), greaterThan(0));
      expect(older.compareTo(newer), lessThan(0));
      expect(newer >= older, isTrue);
      expect(newer >= const PackageVersion(1, 10, 0, 0), isTrue);
      expect(older >= newer, isFalse);
      expect(PackageVersion.tryParse('2.0'), _isVersion('2.0.0.0'));
    });

    test('reads the version from a package full name', () {
      expect(
        PackageVersion.fromPackageName(
          'Microsoft.WindowsCalculator_11.2210.0.0_x64__8wekyb3d8bbwe',
        ),
        _isVersion('11.2210.0.0'),
      );
      expect(PackageVersion.fromPackageName('NoVersionHere'), isNull);
    });
  });

  group('latestPackageVersion', () {
    test('picks the newest main package of the family', () {
      final PackageVersion? latest = latestPackageVersion([
        _package('Microsoft.WindowsCalculator_11.2210.0.0_x64__8wekyb3d8bbwe'),
        _package('Microsoft.WindowsCalculator_11.2405.2.0_neutral_~_8wekyb3d8bbwe'),
      ], familyName: _family);

      expect(latest, _isVersion('11.2405.2.0'));
    });

    test('ignores dependencies and other families', () {
      final PackageVersion? latest = latestPackageVersion([
        _package('Microsoft.UI.Xaml.2.8_8.2310.30001.0_x64__8wekyb3d8bbwe', isDependency: true),
        _package('Microsoft.WindowsNotepad_11.2409.9.0_x64__8wekyb3d8bbwe'),
        _package('Microsoft.WindowsCalculator_11.2210.0.0_x64__8wekyb3d8bbwe'),
      ], familyName: _family);

      expect(latest, _isVersion('11.2210.0.0'));
    });

    test('matches the family regardless of case', () {
      final PackageVersion? latest = latestPackageVersion([
        _package('microsoft.windowscalculator_11.2210.0.0_x64__8WEKYB3D8BBWE'),
      ], familyName: _family);

      expect(latest, isNotNull);
    });

    test('returns null when no package belongs to the family', () {
      expect(
        latestPackageVersion([
          _package('Microsoft.WindowsNotepad_11.2409.9.0_x64__8wekyb3d8bbwe'),
        ], familyName: _family),
        isNull,
      );
    });
  });

  group('PackageMoniker', () {
    test('parses full names, extensions, and bundle resource ids', () {
      expect(
        PackageMoniker.tryParse('Microsoft.UI.Xaml.2.8_8.2501.31001.0_x64__8wekyb3d8bbwe'),
        isA<PackageMoniker>()
            .having((m) => m.familyName, 'familyName', 'Microsoft.UI.Xaml.2.8_8wekyb3d8bbwe')
            .having((m) => m.architecture, 'architecture', 'x64')
            .having((m) => m.version, 'version', _isVersion('8.2501.31001.0')),
      );
      expect(
        PackageMoniker.tryParse('Microsoft.VCLibs.140.00_14.0.33519.0_x64__8wekyb3d8bbwe.APPX'),
        isA<PackageMoniker>()
            .having((m) => m.familyName, 'familyName', 'Microsoft.VCLibs.140.00_8wekyb3d8bbwe')
            .having((m) => m.architecture, 'architecture', 'x64')
            .having((m) => m.version, 'version', _isVersion('14.0.33519.0')),
      );
      expect(
        PackageMoniker.tryParse(
          'Microsoft.WindowsTerminal_1.25.3131.0_neutral_~_8wekyb3d8bbwe.msixbundle',
        ),
        isA<PackageMoniker>()
            .having((m) => m.familyName, 'familyName', 'Microsoft.WindowsTerminal_8wekyb3d8bbwe')
            .having((m) => m.architecture, 'architecture', 'neutral')
            .having((m) => m.version, 'version', _isVersion('1.25.3131.0')),
      );
    });

    test('rejects malformed strings', () {
      for (final raw in const [
        '',
        'NoUnderscores',
        'Only_1.0.0.0_x64_8wekyb3d8bbwe',
        'BadVersion_abc_x64__8wekyb3d8bbwe',
        '_1.0.0.0_x64__8wekyb3d8bbwe',
        'NoArch_1.0.0.0___8wekyb3d8bbwe',
        'NoPub_1.0.0.0_x64__',
      ]) {
        expect(PackageMoniker.tryParse(raw), isNull, reason: raw);
      }
    });

    test('satisfies compares within the same family and architecture only', () {
      const required = PackageMoniker(
        name: 'Microsoft.UI.Xaml.2.8',
        version: PackageVersion(8, 2501, 31001, 0),
        architecture: 'x64',
        publisherId: '8wekyb3d8bbwe',
      );
      final cases = <(String, bool)>[
        ('Microsoft.UI.Xaml.2.8_8.2511.26001.0_x64__8wekyb3d8bbwe', true),
        ('microsoft.ui.xaml.2.8_8.2501.31001.0_X64__8WEKYB3D8BBWE', true),
        ('Microsoft.UI.Xaml.2.8_8.2310.30001.0_x64__8wekyb3d8bbwe', false),
        ('Microsoft.UI.Xaml.2.8_8.2511.26001.0_x86__8wekyb3d8bbwe', false),
        ('Microsoft.VCLibs.140.00_14.0.33728.0_x64__8wekyb3d8bbwe', false),
      ];

      for (final (installed, expected) in cases) {
        expect(
          PackageMoniker.tryParse(installed)?.satisfies(required),
          expected,
          reason: installed,
        );
      }

      const neutralBundle = PackageMoniker(
        name: 'Microsoft.WindowsTerminal',
        version: PackageVersion(1, 25, 3131, 0),
        architecture: 'neutral',
        publisherId: '8wekyb3d8bbwe',
      );
      expect(
        PackageMoniker.tryParse('Microsoft.WindowsTerminal_1.25.3131.0_x64__8wekyb3d8bbwe')
            ?.satisfies(neutralBundle),
        isTrue,
      );
      expect(
        PackageMoniker.tryParse('Microsoft.WindowsTerminal_1.24.0.0_x64__8wekyb3d8bbwe')
            ?.satisfies(neutralBundle),
        isFalse,
      );
    });
  });
}
