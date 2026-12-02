import 'dart:io';

import 'package:fast_immutable_collections/fast_immutable_collections.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:revitool/core/network/api_client.dart';
import 'package:revitool/features/ms_store/data/models/uwp/uwp_package.dart';
import 'package:revitool/features/ms_store/data/repositories/ms_store_repository.dart';
import 'package:revitool/features/ms_store/data/services/package_file_service.dart';
import 'package:revitool/features/ms_store/domain/entities/appx_install_outcome.dart';
import 'package:revitool/features/ms_store/domain/entities/package_info.dart';
import 'package:revitool/features/ms_store/domain/entities/product_details.dart';
import 'package:revitool/features/ms_store/domain/entities/search_product.dart';
import 'package:revitool/features/ms_store/domain/entities/store_download_info.dart';
import 'package:revitool/features/ms_store/domain/entities/store_enums.dart';
import 'package:revitool/features/ms_store/domain/services/store_service.dart';

void main() {
  group('StoreService.install', () {
    late _FakePackageFileService fileService;

    setUp(() => fileService = _FakePackageFileService(_MockApiClient()));

    StoreService service() => StoreService(
      uwpRepository: _FakeStoreRepository(),
      win32Repository: _FakeStoreRepository(),
      fileService: fileService,
    );

    Future<IMap<String, ProcessResult>> install(List<StorePackageFileDownload> downloads) =>
        service()
            .install(downloads: downloads.toISet())
            .then(
              (result) =>
                  result.when(success: (value) => value, failure: (exception) => throw exception),
            );

    test('skips a dependency already installed at a newer version', () async {
      final PackageInfo dep = _dependency(
        'VCLibs',
        'Microsoft.VCLibs.140.00_14.0.30035.0_x64__8wekyb3d8bbwe',
      );
      final PackageInfo app = _app('app', 'Microsoft.Terminal_1.25.0.0_x64__8wekyb3d8bbwe');
      fileService.installedByPackage['Microsoft.VCLibs.140.00'] = [
        (version: '15.0.0.0', architecture: 'x64'),
      ];

      final IMap<String, ProcessResult> results = await install([
        _download(dep, path: r'C:\tmp\vclibs.msix'),
        _download(app, path: r'C:\tmp\terminal.msix'),
      ]);

      expect(fileService.installs.map((i) => i.path), [r'C:\tmp\terminal.msix']);
      expect(results[dep.id]?.exitCode, 0);
      expect(results[app.id]?.exitCode, 0);
    });

    test('skips a dependency installed at the exact same version', () async {
      final PackageInfo dep = _dependency(
        'VCLibs',
        'Microsoft.VCLibs.140.00_14.0.33728.0_x64__8wekyb3d8bbwe',
      );
      final PackageInfo app = _app('app', 'Microsoft.Terminal_1.25.0.0_x64__8wekyb3d8bbwe');
      fileService.installedByPackage['Microsoft.VCLibs.140.00'] = [
        (version: '14.0.33728.0', architecture: 'x64'),
      ];

      final IMap<String, ProcessResult> results = await install([
        _download(dep, path: r'C:\tmp\vclibs.msix'),
        _download(app, path: r'C:\tmp\terminal.msix'),
      ]);

      expect(fileService.installs.map((i) => i.path), [r'C:\tmp\terminal.msix']);
      expect(results[dep.id]?.exitCode, 0);
    });

    test('installs a dependency whose installed version is older', () async {
      final PackageInfo dep = _dependency(
        'VCLibs',
        'Microsoft.VCLibs.140.00_14.0.30035.0_x64__8wekyb3d8bbwe',
      );
      final PackageInfo app = _app('app', 'Microsoft.Terminal_1.25.0.0_x64__8wekyb3d8bbwe');
      fileService.installedByPackage['Microsoft.VCLibs.140.00'] = [
        (version: '14.0.20000.0', architecture: 'x64'),
      ];

      await install([
        _download(dep, path: r'C:\tmp\vclibs.msix'),
        _download(app, path: r'C:\tmp\terminal.msix'),
      ]);

      expect(fileService.installs.map((i) => i.path), [
        r'C:\tmp\vclibs.msix',
        r'C:\tmp\terminal.msix',
      ]);
    });

    // The shape of the reported 0x80073D06: Windows Update had pushed the x64
    // UI.Xaml framework ahead of what the Store offered, so the downloaded
    // copy was older and Windows refused it.
    test('skips a newer dependency instead of failing on the downgrade', () async {
      final PackageInfo x64 = _dependency(
        'UIXamlX64',
        'Microsoft.UI.Xaml.2.8_8.2501.31001.0_x64__8wekyb3d8bbwe',
      );
      final PackageInfo app = _app('app', 'Microsoft.Terminal_1.25.0.0_x64__8wekyb3d8bbwe');
      fileService.installedByPackage['Microsoft.UI.Xaml.2.8'] = [
        (version: '8.2511.26001.0', architecture: 'x64'),
      ];

      final IMap<String, ProcessResult> results = await install([
        _download(x64, path: r'C:\tmp\xaml.msix'),
        _download(app, path: r'C:\tmp\terminal.msix'),
      ]);

      expect(fileService.installs.map((i) => i.path), [r'C:\tmp\terminal.msix']);
      expect(fileService.installs.single.dependencies, isEmpty);
      expect(results[x64.id]?.exitCode, 0);
      expect(results[app.id]?.exitCode, 0);
    });

    test('compares installed dependencies per architecture', () async {
      // Newer x64 framework registered, x86 copy absent: the x86 package is
      // still needed, so a version comparison that ignored architecture would
      // leave the app without it.
      final PackageInfo x86 = _dependency(
        'UIXamlX86',
        'Microsoft.UI.Xaml.2.8_8.2501.31001.0_x86__8wekyb3d8bbwe',
        arch: 'x86',
      );
      final PackageInfo x64 = _dependency(
        'UIXamlX64',
        'Microsoft.UI.Xaml.2.8_8.2501.31001.0_x64__8wekyb3d8bbwe',
      );
      final PackageInfo app = _app('app', 'Microsoft.Terminal_1.25.0.0_x64__8wekyb3d8bbwe');
      fileService.installedByPackage['Microsoft.UI.Xaml.2.8'] = [
        (version: '8.2511.26001.0', architecture: 'x64'),
      ];

      await install([
        _download(x86, path: r'C:\tmp\xaml-x86.msix'),
        _download(x64, path: r'C:\tmp\xaml-x64.msix'),
        _download(app, path: r'C:\tmp\terminal.msix'),
      ]);

      expect(fileService.installs.map((i) => i.path), [
        r'C:\tmp\xaml-x86.msix',
        r'C:\tmp\terminal.msix',
      ]);
      expect(fileService.installs.last.dependencies, [r'C:\tmp\xaml-x86.msix']);
    });

    test('treats ARM64 as its own architecture', () async {
      final PackageInfo arm64 = _dependency(
        'UIXamlArm',
        'Microsoft.UI.Xaml.2.8_8.2501.31001.0_arm64__8wekyb3d8bbwe',
        arch: 'arm64',
      );
      // ARM64 and x64 are both ahead of the offered build, so neither installed.
      fileService.installedByPackage['Microsoft.UI.Xaml.2.8'] = [
        (version: '8.2511.26001.0', architecture: 'x64'),
        (version: '8.2511.26001.0', architecture: 'arm64'),
      ];

      await install([_download(arm64, path: r'C:\tmp\xaml-arm64.msix')]);

      expect(fileService.installs, isEmpty);
    });

    test('installs when the package architecture is unknown', () async {
      final PackageInfo unknown = _dependency(
        'UIXamlUnknown',
        'Microsoft.UI.Xaml.2.8_8.2501.31001.0_x64__8wekyb3d8bbwe',
        arch: '',
      );
      fileService.installedByPackage['Microsoft.UI.Xaml.2.8'] = [
        (version: '8.2511.26001.0', architecture: 'x64'),
      ];

      await install([_download(unknown, path: r'C:\tmp\xaml.msix')]);

      // No information means no skipping: Windows gets the final say.
      expect(fileService.installs.map((i) => i.path), [r'C:\tmp\xaml.msix']);
    });

    test('treats a dependency downgrade refusal as satisfied and keeps going', () async {
      final PackageInfo dep = _dependency(
        'UIXaml',
        'Microsoft.UI.Xaml.2.8_2.8.6.0_x64__8wekyb3d8bbwe',
      );
      final PackageInfo app = _app('app', 'Microsoft.Terminal_1.25.0.0_x64__8wekyb3d8bbwe');
      fileService.outcomes[r'C:\tmp\xaml.msix'] = AppxInstallOutcome.failure(
        hresult: AppxInstallOutcome.hresultDowngrade,
        message: 'a higher version of this package is already installed',
      );

      final IMap<String, ProcessResult> results = await install([
        _download(dep, path: r'C:\tmp\xaml.msix'),
        _download(app, path: r'C:\tmp\terminal.msix'),
      ]);

      expect(results[dep.id]?.exitCode, 0);
      expect(results[app.id]?.exitCode, 0);
      expect(fileService.installs.map((i) => i.path), [
        r'C:\tmp\xaml.msix',
        r'C:\tmp\terminal.msix',
      ]);
      // The refused file is not re-offered to the app transaction.
      expect(fileService.installs.last.dependencies, isEmpty);
    });

    test('treats an already-registered package as satisfied', () async {
      final PackageInfo dep = _dependency(
        'VCLibs',
        'Microsoft.VCLibs.140.00_14.0.33728.0_x64__8wekyb3d8bbwe',
      );
      final PackageInfo app = _app('app', 'Microsoft.Terminal_1.25.0.0_x64__8wekyb3d8bbwe');
      fileService.outcomes[r'C:\tmp\vclibs.msix'] = AppxInstallOutcome.failure(
        hresult: AppxInstallOutcome.hresultAlreadyInstalled,
        message: 'the package is already installed',
      );

      final IMap<String, ProcessResult> results = await install([
        _download(dep, path: r'C:\tmp\vclibs.msix'),
        _download(app, path: r'C:\tmp\terminal.msix'),
      ]);

      expect(results[dep.id]?.exitCode, 0);
      expect(results[app.id]?.exitCode, 0);
      expect(fileService.installs.last.dependencies, isEmpty);
    });

    test('a hard dependency failure does not abort the app install', () async {
      final PackageInfo good = _dependency(
        'VCLibs',
        'Microsoft.VCLibs.140.00_14.0.30035.0_x64__8wekyb3d8bbwe',
      );
      final PackageInfo bad = _dependency(
        'UIXaml',
        'Microsoft.UI.Xaml.2.8_2.8.6.0_x64__8wekyb3d8bbwe',
      );
      final PackageInfo app = _app('app', 'Microsoft.Terminal_1.25.0.0_x64__8wekyb3d8bbwe');
      fileService.outcomes[r'C:\tmp\xaml.msix'] = AppxInstallOutcome.failure(
        hresult: '0x80073CF9',
        message: 'install failed',
      );

      final IMap<String, ProcessResult> results = await install([
        _download(good, path: r'C:\tmp\vclibs.msix'),
        _download(bad, path: r'C:\tmp\xaml.msix'),
        _download(app, path: r'C:\tmp\terminal.msix'),
      ]);

      expect(results[bad.id]?.exitCode, isNot(0));
      expect(results[bad.id]?.stderr, contains('0x80073CF9'));
      expect(results[good.id]?.exitCode, 0);
      expect(results[app.id]?.exitCode, 0);
      expect(fileService.installs.map((i) => i.path), contains(r'C:\tmp\terminal.msix'));

      // The failed package is never offered to the app transaction.
      final Iterable<({String path, List<String> dependencies})> appInstall = fileService.installs
          .where((i) => i.path == r'C:\tmp\terminal.msix');
      expect(appInstall.single.dependencies, [r'C:\tmp\vclibs.msix']);
    });

    test('records a hash failure and still installs the app', () async {
      final PackageInfo dep = _dependency(
        'VCLibs',
        'Microsoft.VCLibs.140.00_14.0.33728.0_x64__8wekyb3d8bbwe',
      );
      final PackageInfo app = _app('app', 'Microsoft.Terminal_1.25.0.0_x64__8wekyb3d8bbwe');
      fileService.failPaths.add(r'C:\tmp\vclibs.msix');

      final IMap<String, ProcessResult> results = await install([
        _download(dep, path: r'C:\tmp\vclibs.msix'),
        _download(app, path: r'C:\tmp\terminal.msix'),
      ]);

      expect(results[dep.id]?.exitCode, 1);
      expect(results[dep.id]?.stderr, contains('Hash verification failed'));
      expect(results[app.id]?.exitCode, 0);
      expect(fileService.installs.map((i) => i.path), [r'C:\tmp\terminal.msix']);
      expect(fileService.installs.single.dependencies, isEmpty);
    });

    test('installs a package that publishes no digest', () async {
      final PackageInfo app = _package(
        'app',
        'Microsoft.Terminal_1.25.0.0_x64__8wekyb3d8bbwe',
        isDependency: false,
        withDigest: false,
      );

      final IMap<String, ProcessResult> results = await install([
        _download(app, path: r'C:\tmp\terminal.msix'),
      ]);

      expect(results[app.id]?.exitCode, 0);
      expect(fileService.digestChecks, isEmpty);
      expect(fileService.installs.map((i) => i.path), [r'C:\tmp\terminal.msix']);
    });

    test('a failing Win32 installer does not stop the UWP install', () async {
      final PackageInfo win32 = _package(
        'win32',
        'SomeApp_1.0.0.0_x64__8wekyb3d8bbwe',
        isDependency: false,
      );
      final PackageInfo app = _app('app', 'Microsoft.Terminal_1.25.0.0_x64__8wekyb3d8bbwe');
      fileService.win32Result = ProcessResult(0, 1, '', 'installer exited 1');

      final IMap<String, ProcessResult> results = await install([
        _download(win32, path: r'C:\tmp\setup.exe', appType: StoreAppType.win32),
        _download(app, path: r'C:\tmp\terminal.msix'),
      ]);

      expect(results[win32.id]?.exitCode, 1);
      expect(results[win32.id]?.stderr, 'installer exited 1');
      expect(results[app.id]?.exitCode, 0);
      expect(fileService.installs.map((i) => i.path), [r'C:\tmp\terminal.msix']);
    });

    test('hashes a shared dependency once per path', () async {
      final PackageInfo shared = _dependency(
        'VCLibs',
        'Microsoft.VCLibs.140.00_14.0.30035.0_x64__8wekyb3d8bbwe',
      );
      final PackageInfo first = _app('first', 'Microsoft.Terminal_1.25.0.0_x64__8wekyb3d8bbwe');
      final PackageInfo second = _app('second', 'Microsoft.Paint_11.0.0.0_x64__8wekyb3d8bbwe');

      await install([
        _download(shared, path: r'C:\tmp\vclibs.msix'),
        _download(first, path: r'C:\tmp\a.msix'),
        _download(shared, path: r'C:\tmp\vclibs.msix'),
        _download(second, path: r'C:\tmp\b.msix'),
      ]);

      expect(fileService.digestChecks.where((p) => p == r'C:\tmp\vclibs.msix'), hasLength(1));
      expect(fileService.identityQueries['Microsoft.VCLibs.140.00'], 1);
    });

    test('preserves the failure message of a rejected package', () async {
      final PackageInfo app = _app('app', 'Microsoft.Terminal_1.25.0.0_x64__8wekyb3d8bbwe');
      fileService.outcomes[r'C:\tmp\terminal.msix'] = AppxInstallOutcome.failure(
        hresult: '0x80073CFF',
        message: 'the package or its dependency could not be found',
      );

      final IMap<String, ProcessResult> results = await install([
        _download(app, path: r'C:\tmp\terminal.msix'),
      ]);

      expect(results[app.id]?.exitCode, 1);
      expect(
        results[app.id]?.stderr,
        '0x80073CFF the package or its dependency could not be found',
      );
    });
  });
}

final class _MockApiClient() extends Mock implements ApiClient;

const String _digest = 'digest';

PackageInfo _dependency(String id, String packageFullName, {String arch = 'x64'}) =>
    _package(id, packageFullName, isDependency: true, arch: arch);

PackageInfo _app(String id, String packageFullName) =>
    _package(id, packageFullName, isDependency: false);

PackageInfo _package(
  String id,
  String packageFullName, {
  required bool isDependency,
  String arch = 'x64',
  bool withDigest = true,
}) {
  return PackageInfo(
    id: id,
    isDependency: isDependency,
    uri: 'https://example.test/$id.msix',
    arch: arch,
    fileModel: FileModel(
      fileName: '$id.msix',
      fileType: 'msix',
      packageFullName: packageFullName,
      digest: withDigest ? _digest : null,
      digestAlgorithm: withDigest ? 'SHA256' : null,
      size: 1024,
    ),
  );
}

StorePackageFileDownload _download(
  PackageInfo package, {
  required String path,
  StoreAppType appType = StoreAppType.uwp,
}) {
  return StorePackageFileDownload(
    downloadId: '9TEST',
    ring: StoreRing.retail,
    appType: appType,
    package: package,
    path: path,
    bytes: package.expectedBytes,
  );
}

final class _FakeStoreRepository() extends StoreRepository {
  @override
  Future<IList<SearchProduct>> searchProducts(
    String query, {
    String market = 'US',
    String locale = 'en-us',
    String mediaType = 'all',
    String age = 'all',
    String price = 'all',
    String category = 'all',
    String subscription = 'all',
  }) async => const ISetConst<SearchProduct>({}).toIList();

  @override
  Future<ProductDetails> getProductDetails(
    String productId, {
    String market = 'US',
    String locale = 'en-us',
  }) async => throw UnimplementedError();

  @override
  Future<ISet<PackageInfo>> getPackages({
    required String productId,
    required StoreRing ring,
  }) async => const ISetConst<PackageInfo>({});

  @override
  Future<String> getPackageDownloadUrl({
    required PackageInfo package,
    required StoreRing ring,
  }) async => package.uri;
}

/// Records install transactions and scripts their outcomes.
final class _FakePackageFileService(super.api) extends PackageFileService {
  final installs = <({String path, List<String> dependencies})>[];
  final digestChecks = <String>[];
  final installedByPackage = <String, List<({String version, String architecture})>>{};
  final identityQueries = <String, int>{};
  final outcomes = <String, AppxInstallOutcome>{};

  final failPaths = <String>{};
  ProcessResult win32Result = ProcessResult(0, 0, '', '');

  @override
  Future<bool> verifyFileDigest({
    required File file,
    required String digest,
    required String algorithm,
  }) async {
    digestChecks.add(file.path);
    return !failPaths.contains(file.path);
  }

  @override
  Future<List<({String version, String architecture})>> installedPackages(
    String packageName,
  ) async {
    identityQueries.update(packageName, (count) => count + 1, ifAbsent: () => 1);
    return installedByPackage[packageName] ?? const [];
  }

  @override
  Future<AppxInstallOutcome> installAppx({
    required String path,
    List<String> dependencies = const [],
  }) async {
    installs.add((path: path, dependencies: dependencies));
    return outcomes[path] ?? AppxInstallOutcome.success;
  }

  @override
  Future<ProcessResult> runWin32Install(String path, List<String> args) async => win32Result;
}
