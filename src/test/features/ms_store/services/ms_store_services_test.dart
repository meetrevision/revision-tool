import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:fast_immutable_collections/fast_immutable_collections.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:revitool/core/error/app_exception.dart';
import 'package:revitool/core/error/result.dart';
import 'package:revitool/core/network/api_client.dart';
import 'package:revitool/features/appx/appx.dart';
import 'package:revitool/features/ms_store/data/cache/store_cache.dart';
import 'package:revitool/features/ms_store/data/datasources/fe3_delivery_client.dart';
import 'package:revitool/features/ms_store/data/datasources/store_catalog_client.dart';
import 'package:revitool/features/ms_store/data/datasources/store_edge_client.dart';
import 'package:revitool/features/ms_store/data/models/uwp/uwp_package.dart';
import 'package:revitool/features/ms_store/data/repositories/ms_store_repository.dart';
import 'package:revitool/features/ms_store/data/services/package_file_service.dart';
import 'package:revitool/features/ms_store/data/services/uwp_xml_parser.dart';
import 'package:revitool/features/ms_store/domain/entities/package_info.dart';
import 'package:revitool/features/ms_store/domain/entities/product_details.dart';
import 'package:revitool/features/ms_store/domain/entities/search_product.dart';
import 'package:revitool/features/ms_store/domain/entities/store_download_info.dart';
import 'package:revitool/features/ms_store/domain/entities/store_enums.dart';
import 'package:revitool/features/ms_store/domain/services/store_service.dart';

import '../../../helpers/fake_appx_repository.dart';

void main() {
  setUpAll(() {
    registerFallbackValue(Uri.parse('https://example.test'));
    registerFallbackValue(Options());
  });

  group('MS Store network services', () {
    late _MockApiClient apiClient;

    setUp(() {
      UwpStoreRepository.clearSession();
      apiClient = _MockApiClient();
    });

    test('search parses products from ApiClient response', () async {
      when(() => apiClient.get<dynamic>(any<Uri>(), options: any<Options?>(named: 'options')))
          .thenAnswer(
            (_) async => Result<Response<dynamic>>.success(
              Response<dynamic>(
                requestOptions: RequestOptions(),
                statusCode: 200,
                data: {
                  'productsList': [
                    {'productId': '9TEST', 'title': 'Test App'},
                  ],
                },
              ),
            ),
          );

      final IList<SearchProduct> products = await _uwpRepository(apiClient).searchProducts('test');
      expect(products.single.id, '9TEST');
    });

    test('product details parses ApiClient response', () async {
      when(() => apiClient.get<dynamic>(any<Uri>(), options: any<Options?>(named: 'options')))
          .thenAnswer(
            (_) async => Result<Response<dynamic>>.success(
              Response<dynamic>(
                requestOptions: RequestOptions(),
                statusCode: 200,
                data: {'productId': '9TEST', 'title': 'Test App'},
              ),
            ),
          );

      final ProductDetails details = await _uwpRepository(apiClient).getProductDetails('9TEST');

      expect(details.title, 'Test App');
    });

    test('UWP repository parses packages and resolves session URL', () async {
      final parser = _FakeUwpXmlParser();
      final UwpStoreRepository repository = _uwpRepositoryWithParser(apiClient, parser);
      var unsecurePostCalls = 0;
      var downloadUriCalls = 0;

      when(() => apiClient.get<dynamic>(any<Uri>()))
          .thenAnswer((_) async => _response(data: _uwpProductJson()));
      when(
        () => apiClient.post<dynamic>(
          any<Uri>(),
          data: any<Object?>(named: 'data'),
          options: any<Options?>(named: 'options'),
        ),
      ).thenAnswer((invocation) async {
        final uri = invocation.positionalArguments.first as Uri;
        if (uri.path.endsWith('/secured')) {
          downloadUriCalls++;
          return _response(data: '<download-url />');
        }

        unsecurePostCalls++;
        return _response(data: unsecurePostCalls == 1 ? '<cookie />' : _uwpPackageXml);
      });

      final ISet<PackageInfo> packages = await repository.getPackages(
        productId: '9TEST',
        ring: StoreRing.retail,
      );
      final PackageInfo package = packages.single;
      final String url = await repository.getPackageDownloadUrl(
        package: package,
        ring: StoreRing.retail,
      );

      expect(package.isDependency, isTrue);
      expect(package.arch, 'x64');
      expect(package.updateIdentity?.id, 'download-id');
      expect(package.fileModel?.verificationDigest, 'sha256-digest');
      expect(url, 'https://example.test/session.appx');
      expect(downloadUriCalls, 1);
    });

    test('UWP repository propagates category HTTP failure', () async {
      final UwpStoreRepository repository = _uwpRepositoryWithParser(
        apiClient,
        _FakeUwpXmlParser(),
      );

      when(
        () => apiClient.post<dynamic>(
          any<Uri>(),
          data: any<Object?>(named: 'data'),
          options: any<Options?>(named: 'options'),
        ),
      ).thenAnswer((_) async => _response(data: '<cookie />'));
      when(() => apiClient.get<dynamic>(any<Uri>()))
          .thenAnswer((_) async => _response(statusCode: 500, data: 'category failure'));

      expect(
        () => repository.getPackages(productId: '9TEST', ring: StoreRing.retail),
        throwsA(isA<HttpStatusException>()),
      );
    });

    test('UWP repository fails when product misses WU category ID', () async {
      final UwpStoreRepository repository = _uwpRepositoryWithParser(
        apiClient,
        _FakeUwpXmlParser(),
      );

      when(
        () => apiClient.post<dynamic>(
          any<Uri>(),
          data: any<Object?>(named: 'data'),
          options: any<Options?>(named: 'options'),
        ),
      ).thenAnswer((_) async => _response(data: '<cookie />'));
      when(() => apiClient.get<dynamic>(any<Uri>()))
          .thenAnswer((_) async => _response(data: _uwpProductJson(wuCategoryId: null)));

      expect(
        () => repository.getPackages(productId: '9TEST', ring: StoreRing.retail),
        throwsA(isA<UnexpectedNetworkException>()),
      );
    });

    test('Win32 repository uses product details installer first', () async {
      final Win32StoreRepository repository = _win32Repository(apiClient);
      when(() => apiClient.get<dynamic>(any<Uri>(), options: any<Options?>(named: 'options')))
          .thenAnswer(
            (_) async => Result<Response<dynamic>>.success(
              Response<dynamic>(
                requestOptions: RequestOptions(),
                statusCode: 200,
                data: _win32DetailsJson,
              ),
            ),
          );

      final ISet<PackageInfo> packages = await repository.getPackages(
        productId: 'XPTEST',
        ring: StoreRing.retail,
      );
      final PackageInfo package = packages.single;

      expect(package.uri, 'https://example.test/app.exe');
      expect(package.arch, 'x64');
      expect(package.fileModel?.digest, 'abcdef');
      expect(package.fileModel?.digestAlgorithm, 'SHA256');
      expect(package.commandLines, '/quiet');
    });

    test('Win32 repository falls back to manifest API', () async {
      when(() => apiClient.get<dynamic>(any<Uri>(), options: any<Options?>(named: 'options')))
          .thenAnswer(
            (_) async => Result<Response<dynamic>>.success(
              Response<dynamic>(
                requestOptions: RequestOptions(),
                statusCode: 200,
                data: {'productId': 'XPTEST'},
              ),
            ),
          );
      when(() => apiClient.get<dynamic>(any<Uri>())).thenAnswer(
        (_) async => Result<Response<dynamic>>.success(
          Response<dynamic>(
            requestOptions: RequestOptions(),
            statusCode: 200,
            data: _win32ManifestJson,
          ),
        ),
      );

      final ISet<PackageInfo> packages = await _win32Repository(apiClient)
          .getPackages(productId: 'XPTEST', ring: StoreRing.retail);
      final PackageInfo package = packages.single;

      expect(package.uri, 'https://example.test/manifest.msi');
      expect(package.arch, 'x64');
      expect(package.fileModel?.digest, 'feedface');
      expect(package.commandLines, '/silent');
    });

    test('Win32 repository propagates manifest API failure', () async {
      when(() => apiClient.get<dynamic>(any<Uri>(), options: any<Options?>(named: 'options')))
          .thenAnswer(
            (_) async => Result<Response<dynamic>>.success(
              Response<dynamic>(
                requestOptions: RequestOptions(),
                statusCode: 200,
                data: {'productId': 'XPTEST'},
              ),
            ),
          );
      when(() => apiClient.get<dynamic>(any<Uri>()))
          .thenAnswer((_) async => const Result<Response<dynamic>>.failure(NetworkException()));

      expect(
        () => _win32Repository(apiClient).getPackages(productId: 'XPTEST', ring: StoreRing.retail),
        throwsA(isA<NetworkException>()),
      );
    });

    test('package downloads delegate to ApiClient and preserve progress', () async {
      final Directory tempDir = Directory.systemTemp.createTempSync('ms_store_file_service_test_');
      final path = '${tempDir.path}\\package.msix';
      final progress = <double>[];

      when(
        () => apiClient.downloadFile(
          any<Uri>(),
          any<String>(),
          onReceiveProgress: any<ProgressCallback?>(named: 'onReceiveProgress'),
          cancelToken: any<CancelToken?>(named: 'cancelToken'),
        ),
      ).thenAnswer((invocation) async {
        final callback = invocation.namedArguments[#onReceiveProgress] as ProgressCallback?;
        callback?.call(5, 10);
        return Result<Response<dynamic>>.success(
          Response<dynamic>(requestOptions: RequestOptions(), statusCode: 200),
        );
      });

      final Result<void> result = await PackageFileService(apiClient).download(
        'https://example.test/package.msix',
        path,
        onProgress: (count, total) => progress.add(count / total),
      );

      expect(result, isA<Success<void>>());
      expect(progress, [0.5]);

      tempDir.deleteSync(recursive: true);
    });

    test('service package download delegates to ApiClient', () async {
      final StoreService service = _service(
        apiClient,
        uwpRepository: _FakeStoreRepository({
          '9TEST': {_sharedPackage(digest: 'digest', size: 12)},
        }),
      );
      final progress = <double>[];

      when(
        () => apiClient.downloadFile(
          any<Uri>(),
          any<String>(),
          onReceiveProgress: any<ProgressCallback?>(named: 'onReceiveProgress'),
          cancelToken: any<CancelToken?>(named: 'cancelToken'),
        ),
      ).thenAnswer((invocation) async {
        final callback = invocation.namedArguments[#onReceiveProgress] as ProgressCallback?;
        callback?.call(6, 12);
        return Result<Response<dynamic>>.success(
          Response<dynamic>(requestOptions: RequestOptions(), statusCode: 200),
        );
      });

      try {
        final Result<ISet<StorePackageFileDownload>> result = await service.download(
          ring: StoreRing.retail,
          packagesByProductId: {
            '9TEST': [_sharedPackage(digest: 'digest', size: 12)],
          }.lock,
          cancelToken: CancelToken(),
          onProgress: (value) => progress.add(value.fileProgress),
        );

        expect(result, isA<Success<ISet<StorePackageFileDownload>>>());
        expect(progress, [0.5, 1]);
      } finally {
        await service.cleanup();
      }
    });

    test('cancelled download does not succeed or poison the next download', () async {
      final StoreService service = _service(
        apiClient,
        uwpRepository: _FakeStoreRepository({
          '9TEST': {_sharedPackage(digest: 'digest', size: 12)},
        }),
      );
      final PackageInfo package = _sharedPackage(digest: 'digest', size: 12);
      var attempts = 0;
      final firstToken = CancelToken();

      when(
        () => apiClient.downloadFile(
          any<Uri>(),
          any<String>(),
          onReceiveProgress: any<ProgressCallback?>(named: 'onReceiveProgress'),
          cancelToken: any<CancelToken?>(named: 'cancelToken'),
        ),
      ).thenAnswer((invocation) async {
        attempts++;
        final path = invocation.positionalArguments[1] as String;
        final file = File(path)..parent.createSync(recursive: true);
        if (attempts == 1) {
          file.writeAsStringSync('partial');
          firstToken.cancel('cancelled');
          return const Result<Response<dynamic>>.failure(CancelledRequestException());
        }
        file.writeAsStringSync('complete data');
        return _response();
      });

      try {
        final Result<ISet<StorePackageFileDownload>> firstResult = await service.download(
          ring: StoreRing.retail,
          packagesByProductId: {
            '9TEST': [package],
          }.lock,
          cancelToken: firstToken,
          onProgress: (_) {},
        );
        expect(firstResult, isA<Failure<ISet<StorePackageFileDownload>>>());

        final Result<ISet<StorePackageFileDownload>> secondResult = await service.download(
          ring: StoreRing.retail,
          packagesByProductId: {
            '9TEST': [package],
          }.lock,
          cancelToken: CancelToken(),
          onProgress: (_) {},
        );
        expect(secondResult, isA<Success<ISet<StorePackageFileDownload>>>());
        expect(attempts, 2);
      } finally {
        await service.cleanup();
      }
    });

    test('single download skips a valid existing file', () async {
      final List<int> bytes = utf8.encode('downloaded package');
      final String digest = base64.encode(sha256.convert(bytes).bytes);
      final StoreService service = _service(apiClient);
      final PackageInfo package = _sharedPackage(digest: digest, size: 0);
      final IMap<String, List<PackageInfo>> packagesByProductId = {
        '9TEST': [package],
      }.lock;

      when(
        () => apiClient.downloadFile(
          any<Uri>(),
          any<String>(),
          onReceiveProgress: any<ProgressCallback?>(named: 'onReceiveProgress'),
          cancelToken: any<CancelToken?>(named: 'cancelToken'),
        ),
      ).thenAnswer((invocation) async {
        final path = invocation.positionalArguments[1] as String;
        final callback = invocation.namedArguments[#onReceiveProgress] as ProgressCallback?;
        final file = File(path)..parent.createSync(recursive: true);
        file.writeAsBytesSync(bytes);
        callback?.call(bytes.length, bytes.length);
        return Result<Response<dynamic>>.success(
          Response<dynamic>(requestOptions: RequestOptions(), statusCode: 200),
        );
      });

      try {
        await service.download(
          ring: StoreRing.retail,
          packagesByProductId: packagesByProductId,
          cancelToken: CancelToken(),
          onProgress: (_) {},
        );
        await service.download(
          ring: StoreRing.retail,
          packagesByProductId: packagesByProductId,
          cancelToken: CancelToken(),
          onProgress: (_) {},
        );

        verify(
          () => apiClient.downloadFile(
            any<Uri>(),
            any<String>(),
            onReceiveProgress: any<ProgressCallback?>(named: 'onReceiveProgress'),
            cancelToken: any<CancelToken?>(named: 'cancelToken'),
          ),
        ).called(1);
      } finally {
        await service.cleanup();
      }
    });

    test('getPackages includes 32-bit deps for target arch', () async {
      final StoreService service = _service(
        apiClient,
        uwpRepository: _FakeStoreRepository({
          '9TEST': {
            _mainPackage(id: 'm64', fileName: 'main-x64', digest: 'a', size: 1),
            _mainPackage(id: 'm86', fileName: 'main-x86', digest: 'b', size: 1, arch: 'x86'),
            _sharedPackage(id: 'd86', fileName: 'dep-x86', digest: 'c', size: 1, arch: 'x86'),
            _mainPackage(id: 'ma64', fileName: 'main-arm64', digest: 'd', size: 1, arch: 'arm64'),
            _sharedPackage(id: 'da', fileName: 'dep-arm', digest: 'e', size: 1, arch: 'arm'),
          },
        }),
      );
      Future<Set<String>> names(StoreArch arch) => service
          .getPackages(productIds: ['9TEST'], ring: StoreRing.retail, arch: arch)
          .then(
            (r) => r.when(
              success: (m) => m['9TEST']!.map((p) => p.fileModel!.fileName!).toSet(),
              failure: (e) => throw e,
            ),
          );
      expect(await names(StoreArch.x64), {'main-x64', 'dep-x86'});
      expect(await names(StoreArch.arm64), {'main-arm64', 'dep-arm'});
    });

    test('batch download shares package paths between products', () async {
      final List<int> bytes = utf8.encode('shared dependency');
      final String digest = base64.encode(sha256.convert(bytes).bytes);
      final PackageInfo firstPackage = _sharedPackage(
        id: 'first',
        fileName: 'shared-a',
        digest: digest,
        size: bytes.length,
      );
      final PackageInfo secondPackage = _sharedPackage(
        id: 'second',
        fileName: 'shared-a',
        digest: digest,
        size: bytes.length,
      );
      final PackageInfo firstMainPackage = _mainPackage(
        id: 'first-main',
        fileName: 'first-main',
        digest: digest,
        size: bytes.length,
      );
      final PackageInfo secondMainPackage = _mainPackage(
        id: 'second-main',
        fileName: 'second-main',
        digest: digest,
        size: bytes.length,
      );
      final StoreService service = _service(
        apiClient,
        uwpRepository: _FakeStoreRepository({
          '9FIRST': {firstPackage, firstMainPackage},
          '9SECOND': {secondPackage, secondMainPackage},
        }),
      );
      final progress = <int>[];
      final downloadPaths = <String>[];

      when(
        () => apiClient.downloadFile(
          any<Uri>(),
          any<String>(),
          onReceiveProgress: any<ProgressCallback?>(named: 'onReceiveProgress'),
          cancelToken: any<CancelToken?>(named: 'cancelToken'),
        ),
      ).thenAnswer((invocation) async {
        final path = invocation.positionalArguments[1] as String;
        downloadPaths.add(path);
        final callback = invocation.namedArguments[#onReceiveProgress] as ProgressCallback?;
        final file = File(path)..parent.createSync(recursive: true);
        file.writeAsBytesSync(bytes);
        callback?.call(bytes.length, bytes.length);
        return Result<Response<dynamic>>.success(
          Response<dynamic>(requestOptions: RequestOptions(), statusCode: 200),
        );
      });

      try {
        final StorePackagesByProductId packagesByProductId = await service
            .getPackages(
              productIds: ['9FIRST', '9SECOND'],
              ring: StoreRing.retail,
              arch: StoreArch.all,
            )
            .then(
              (result) =>
                  result.when(success: (value) => value, failure: (exception) => throw exception),
            );
        final Result<ISet<StorePackageFileDownload>> result = await service.download(
          ring: StoreRing.retail,
          packagesByProductId: packagesByProductId,
          cancelToken: CancelToken(),
          onProgress: (value) => progress.add(value.completedCount),
        );

        expect(result, isA<Success<ISet<StorePackageFileDownload>>>());
        verify(
          () => apiClient.downloadFile(
            any<Uri>(),
            any<String>(),
            onReceiveProgress: any<ProgressCallback?>(named: 'onReceiveProgress'),
            cancelToken: any<CancelToken?>(named: 'cancelToken'),
          ),
        ).called(3);
        expect(downloadPaths, contains(endsWith(r'Retail\Dependencies\shared-a.appx')));
        expect(downloadPaths, contains(endsWith(r'Retail\first-main.appx')));
        expect(downloadPaths, contains(endsWith(r'Retail\second-main.appx')));
        expect(progress.last, 4);
      } finally {
        await service.cleanup();
      }
    });

    test('mixed app type batch succeeds', () async {
      final StoreService service = _service(apiClient);
      when(
        () => apiClient.downloadFile(
          any<Uri>(),
          any<String>(),
          onReceiveProgress: any<ProgressCallback?>(named: 'onReceiveProgress'),
          cancelToken: any<CancelToken?>(named: 'cancelToken'),
        ),
      ).thenAnswer(
        (_) async => Result<Response<dynamic>>.success(
          Response<dynamic>(requestOptions: RequestOptions(), statusCode: 200),
        ),
      );
      final Result<ISet<StorePackageFileDownload>> result = await service.download(
        ring: StoreRing.retail,
        packagesByProductId: {
          '9TEST': [_sharedPackage(digest: 'digest', size: 12)],
          'XPTEST': [_win32Package()],
        }.lock,
        cancelToken: CancelToken(),
        onProgress: (_) {},
      );

      expect(result, isA<Success<ISet<StorePackageFileDownload>>>());
    });

    test('install delegates selected packages', () async {
      final recording = _RecordingPackageFileService(apiClient);
      final PackageInfo package = _win32Package();
      final StoreService service = _service(
        apiClient,
        win32Repository: _FakeStoreRepository({
          'XPTEST': {package},
        }),
        fileService: recording,
      );

      when(
        () => apiClient.downloadFile(
          any<Uri>(),
          any<String>(),
          onReceiveProgress: any<ProgressCallback?>(named: 'onReceiveProgress'),
          cancelToken: any<CancelToken?>(named: 'cancelToken'),
        ),
      ).thenAnswer(
        (_) async => Result<Response<dynamic>>.success(
          Response<dynamic>(requestOptions: RequestOptions(), statusCode: 200),
        ),
      );

      try {
        final ISet<StorePackageFileDownload> downloads = await service
            .download(
              ring: StoreRing.retail,
              packagesByProductId: {
                'XPTEST': [package],
              }.lock,
              cancelToken: CancelToken(),
              onProgress: (_) {},
            )
            .then(
              (result) =>
                  result.when(success: (value) => value, failure: (exception) => throw exception),
            );
        final Result<IMap<String, ProcessResult>> installResult = await service.install(
          downloads: downloads,
        );

        expect(installResult, isA<Success<IMap<String, ProcessResult>>>());
        expect(recording.win32InstallPaths, isNotEmpty);
      } finally {
        await service.cleanup();
      }
    });

    test('UWP parser stores SHA256 AdditionalDigest for verification', () {
      const packageDigest = 'h2VpDinRGUSRY9f04ZJbJoQDWD8=';
      const packageSha256 = 'WWxxdcCw+iftKSpE9GgfaHcgp3404Ae/bEA9GUDkYAU=';
      final UwpPackageResponse response = UwpXmlParser.parsePackageListXml('''
<Root>
  <SyncUpdatesResult>
    <ExtendedUpdateInfo>
      <Updates>
        <Update>
          <ID>update-id</ID>
          <Xml>
            <Files>
              <File FileName="2a0007f4.appx" Digest="$packageDigest" DigestAlgorithm="SHA1" Size="6050794" Modified="2024-03-29T23:22:35.0330032Z" InstallerSpecificIdentifier="Microsoft.VCLibs.140.00.UWPDesktop_14.0.33728.0_x86__8wekyb3d8bbwe">
                <AdditionalDigest Algorithm="SHA256">$packageSha256</AdditionalDigest>
              </File>
            </Files>
            <ExtendedProperties IsAppxFramework="true" PackageIdentityName="Microsoft.VCLibs.140.00.UWPDesktop" />
          </Xml>
        </Update>
      </Updates>
    </ExtendedUpdateInfo>
    <NewUpdates>
      <UpdateInfo>
        <ID>update-id</ID>
        <Xml>
          <UpdateIdentity UpdateID="download-id" RevisionNumber="1" />
          <ApplicabilityRules>
            <Metadata>
              <AppxPackageMetadata>
                <AppxMetadata PackageMoniker="Microsoft.VCLibs.140.00.UWPDesktop_14.0.33728.0_x86__8wekyb3d8bbwe" />
              </AppxPackageMetadata>
            </Metadata>
          </ApplicabilityRules>
        </Xml>
      </UpdateInfo>
    </NewUpdates>
  </SyncUpdatesResult>
</Root>
''');

      final FileModel file = response.updates.single.xml.fileModel.single;
      expect(file.digest, packageDigest);
      expect(file.digestAlgorithm, 'SHA1');
      expect(file.additionalDigest, packageSha256);
      expect(file.additionalDigestAlgorithm, 'SHA256');
      expect(file.verificationDigest, packageSha256);
      expect(file.verificationDigestAlgorithm, 'SHA256');
    });

    test('file digest verifier supports Store SHA1 and SHA256 base64', () async {
      final Directory tempDir = Directory.systemTemp.createTempSync('ms_store_digest_test_');
      final file = File('${tempDir.path}\\package.appx')..writeAsStringSync('store-digest');
      final List<int> bytes = file.readAsBytesSync();
      final String sha1Base64 = base64.encode(sha1.convert(bytes).bytes);
      final String sha256Base64 = base64.encode(sha256.convert(bytes).bytes);
      final sha256Hex = sha256.convert(bytes).toString();

      final service = PackageFileService(apiClient);

      expect(
        await service.verifyFileDigest(file: file, digest: sha1Base64, algorithm: 'SHA1'),
        isTrue,
      );
      expect(
        await service.verifyFileDigest(file: file, digest: sha256Base64, algorithm: 'SHA256'),
        isTrue,
      );
      expect(
        await service.verifyFileDigest(file: file, digest: sha256Hex, algorithm: 'SHA256'),
        isTrue,
      );

      tempDir.deleteSync(recursive: true);
    });
  });

  group('StoreService.install UWP dependencies', () {
    late _MockApiClient apiClient;
    final StorePackageFileDownload xamlX64 = _uwpDownload(
      id: 'dep-xaml-x64',
      moniker: 'Microsoft.UI.Xaml.2.8_8.2501.31001.0_x64__8wekyb3d8bbwe',
      isDependency: true,
    );
    final StorePackageFileDownload xamlX86 = _uwpDownload(
      id: 'dep-xaml-x86',
      moniker: 'Microsoft.UI.Xaml.2.8_8.2501.31001.0_x86__8wekyb3d8bbwe',
      arch: 'x86',
      isDependency: true,
    );
    final StorePackageFileDownload vcLibsX64 = _uwpDownload(
      id: 'dep-vclibs-x64',
      moniker: 'Microsoft.VCLibs.140.00.UWPDesktop_14.0.33728.0_x64__8wekyb3d8bbwe',
      isDependency: true,
    );
    final StorePackageFileDownload terminal = _uwpDownload(
      id: 'main-terminal',
      moniker: 'Microsoft.WindowsTerminal_1.25.3131.0_neutral_~_8wekyb3d8bbwe',
      isDependency: false,
    );

    setUp(() => apiClient = _MockApiClient());

    test(
      'skips downloading and installing satisfied UWP packages when skipInstalled is true',
      () async {
        final recording = _RecordingPackageFileService(apiClient);
        final appx = FakeAppxRepository(
          currentUserRows: [
            _frameworkRow('Microsoft.UI.Xaml.2.8_8.2511.26001.0_x64__8wekyb3d8bbwe'),
            _frameworkRow('Microsoft.WindowsTerminal_1.26.0.0_x64__8wekyb3d8bbwe'),
          ],
        );
        final StoreService service = _service(
          apiClient,
          fileService: recording,
          appxRepository: appx,
        );
        final downloadedPaths = <String>[];
        final progress = <StorePackageDownloadProgress>[];
        when(
          () => apiClient.downloadFile(
            any<Uri>(),
            any<String>(),
            onReceiveProgress: any<ProgressCallback?>(named: 'onReceiveProgress'),
            cancelToken: any<CancelToken?>(named: 'cancelToken'),
          ),
        ).thenAnswer((invocation) async {
          downloadedPaths.add(invocation.positionalArguments[1] as String);
          return _response();
        });

        final IMap<String, List<PackageInfo>> packages = {
          '9N0DX20HK701': [xamlX64.package, xamlX86.package, terminal.package],
        }.lock;

        try {
          final ISet<StorePackageFileDownload> skippedDownloads = await service
              .download(
                ring: .releasePreview,
                packagesByProductId: packages,
                cancelToken: CancelToken(),
                skipInstalled: true,
                onProgress: progress.add,
              )
              .then((r) => r.when(success: (v) => v, failure: (e) => throw e));

          expect(downloadedPaths, [endsWith('${xamlX86.package.progressName}.appx')]);
          expect(progress.last.completedCount, 3);
          expect(progress.last.fileProgress, 1.0);

          final Result<IMap<String, ProcessResult>> installResult = await service.install(
            downloads: skippedDownloads,
          );
          expect(
            installResult,
            isA<Success<IMap<String, ProcessResult>>>()
                .having((s) => s.value[xamlX64.package.id]?.exitCode, 'xamlX64 exitCode', 0)
                .having((s) => s.value[xamlX86.package.id]?.exitCode, 'xamlX86 exitCode', 0)
                .having((s) => s.value[terminal.package.id]?.exitCode, 'terminal exitCode', 0),
          );
          expect(recording.appxInstallPaths, [endsWith('${xamlX86.package.progressName}.appx')]);

          downloadedPaths.clear();
          await service.download(
            ring: .releasePreview,
            packagesByProductId: packages,
            cancelToken: CancelToken(),
            onProgress: (_) {},
          );
          expect(downloadedPaths, hasLength(3));
        } finally {
          await service.cleanup();
        }
      },
    );

    test('skips satisfied same-arch dep and neutral main bundle while installing missing arch or newer', () async {
      final recording = _RecordingPackageFileService(apiClient);
      final appx = FakeAppxRepository(
        currentUserRows: [
          _frameworkRow('Microsoft.UI.Xaml.2.8_8.2511.26001.0_x64__8wekyb3d8bbwe'),
          _frameworkRow('Microsoft.VCLibs.140.00.UWPDesktop_14.0.30000.0_x64__8wekyb3d8bbwe'),
          _frameworkRow('Microsoft.WindowsTerminal_1.25.3131.0_x64__8wekyb3d8bbwe'),
        ],
      );

      final Result<IMap<String, ProcessResult>> result = await _service(
        apiClient,
        fileService: recording,
        appxRepository: appx,
      ).install(downloads: {terminal, xamlX64, xamlX86, vcLibsX64}.lock);

      expect(
        result,
        isA<Success<IMap<String, ProcessResult>>>()
            .having((s) => s.value[xamlX64.package.id]?.exitCode, 'skipped dep exitCode', 0)
            .having((s) => s.value[terminal.package.id]?.exitCode, 'skipped main exitCode', 0),
      );
      expect(recording.appxInstallPaths, [xamlX86.path, vcLibsX64.path]);
    });

    test('absorbs 0x80073D06 on deps and main UWP packages without pre-check', () async {
      final recording = _RecordingPackageFileService(
        apiClient,
        onAppxInstall: (path) async => switch (path) {
          final p when p == xamlX64.path || p == terminal.path => throw _psError('0x80073D06'),
          final p when p == xamlX86.path => ProcessResult(0, 1, '', 'HRESULT: 0x80073d06'),
          _ => ProcessResult(0, 0, '', ''),
        },
      );
      final StoreService service = _service(
        apiClient,
        fileService: recording,
        appxRepository: FakeAppxRepository(bridgeError: FakeBridgeMissing()),
      );

      final Result<IMap<String, ProcessResult>> withMain = await service.install(
        downloads: {xamlX64, terminal}.lock,
      );
      final Result<IMap<String, ProcessResult>> depsOnly = await service.install(
        downloads: {xamlX64, xamlX86}.lock,
      );

      expect(
        withMain,
        isA<Success<IMap<String, ProcessResult>>>()
            .having((s) => s.value[xamlX64.package.id]?.exitCode, 'dep exitCode', 0)
            .having((s) => s.value[terminal.package.id]?.exitCode, 'main exitCode', 0),
      );
      expect(
        depsOnly,
        isA<Success<IMap<String, ProcessResult>>>()
            .having((s) => s.value[xamlX64.package.id]?.exitCode, 'thrown exitCode', 0)
            .having((s) => s.value[xamlX86.package.id]?.exitCode, 'returned exitCode', 0),
      );
      expect(recording.appxInstallPaths, [xamlX64.path, terminal.path, xamlX64.path, xamlX86.path]);
    });

    test('continues past non-downgrade dependency failure and reflects UWP main outcome', () async {
      final okRecording = _RecordingPackageFileService(
        apiClient,
        onAppxInstall: (path) async =>
            path == xamlX64.path ? throw _psError('0x80073D02') : ProcessResult(0, 0, '', ''),
      );
      final failRecording = _RecordingPackageFileService(
        apiClient,
        onAppxInstall: (path) async =>
            throw _psError(path == xamlX64.path ? '0x80073D02' : '0x80073CF3'),
      );

      expect(
        await _service(
          apiClient,
          fileService: okRecording,
        ).install(downloads: {xamlX64, terminal}.lock),
        isA<Success<IMap<String, ProcessResult>>>(),
      );
      expect(okRecording.appxInstallPaths, [xamlX64.path, terminal.path]);

      expect(
        await _service(
          apiClient,
          fileService: failRecording,
        ).install(downloads: {xamlX64, terminal}.lock),
        isA<Failure<IMap<String, ProcessResult>>>(),
      );
      expect(failRecording.appxInstallPaths, [xamlX64.path, terminal.path]);
    });

    test(
      'fails on non-downgrade dep error without active UWP main, main error, or bad hash',
      () async {
        final win32 = StorePackageFileDownload(
          downloadId: 'mixed',
          ring: .retail,
          appType: .win32,
          package: _win32Package(),
          path: r'C:\temp\app.exe',
          bytes: 100,
        );
        final StorePackageFileDownload hashedDep = _uwpDownload(
          id: 'dep-bad-hash',
          moniker: 'Microsoft.UI.Xaml.2.8_8.2501.31001.0_x64__8wekyb3d8bbwe',
          isDependency: true,
          digest: 'bad-digest',
        );
        final StoreService accessDenied = _service(
          apiClient,
          fileService: _RecordingPackageFileService(
            apiClient,
            onAppxInstall: (_) async => throw _psError('0x80070005'),
          ),
        );
        final StoreService badHash = _service(
          apiClient,
          fileService: _RecordingPackageFileService(apiClient, digestValid: false),
        );

        expect(
          await accessDenied.install(downloads: {vcLibsX64}.lock),
          isA<Failure<IMap<String, ProcessResult>>>(),
        );
        expect(
          await accessDenied.install(downloads: {vcLibsX64, win32}.lock),
          isA<Failure<IMap<String, ProcessResult>>>(),
        );
        expect(
          await accessDenied.install(downloads: {terminal}.lock),
          isA<Failure<IMap<String, ProcessResult>>>(),
        );
        expect(
          await badHash.install(downloads: {hashedDep, terminal}.lock),
          isA<Failure<IMap<String, ProcessResult>>>(),
        );
      },
    );

    test('installAppxDependency skips satisfied bundled files and absorbs 0x80073D06', () async {
      const bundledDir = r'C:\Program Files\Revision Tool\packages\appx';
      const fileName = 'Microsoft.VCLibs.140.00_14.0.33519.0_x64__8wekyb3d8bbwe.appx';
      const bundledPath = '$bundledDir\\$fileName';
      final skippedRecording = _RecordingPackageFileService(apiClient);
      final downgradeRecording = _RecordingPackageFileService(
        apiClient,
        onAppxInstall: (_) async => throw _psError('0x80073D06'),
      );

      expect(
        await _service(
          apiClient,
          fileService: skippedRecording,
          appxRepository: FakeAppxRepository(
            currentUserRows: [
              _frameworkRow('Microsoft.VCLibs.140.00_14.0.33728.0_x64__8wekyb3d8bbwe'),
            ],
          ),
        ).installAppxDependency(bundledPath),
        isA<Success<ProcessResult>>().having((s) => s.value.exitCode, 'exitCode', 0),
      );
      expect(skippedRecording.appxInstallPaths, isEmpty);

      expect(
        await _service(
          apiClient,
          fileService: downgradeRecording,
        ).installAppxDependency(bundledPath),
        isA<Success<ProcessResult>>().having((s) => s.value.exitCode, 'exitCode', 0),
      );
      expect(downgradeRecording.appxInstallPaths, [bundledPath]);
    });

    test('install with skipInstalled false forces Add-AppxPackage when installed', () async {
      final appx = FakeAppxRepository(
        currentUserRows: [
          _frameworkRow('Microsoft.UI.Xaml.2.8_8.2511.26001.0_x64__8wekyb3d8bbwe'),
          _frameworkRow('Microsoft.WindowsTerminal_1.25.3131.0_x64__8wekyb3d8bbwe'),
        ],
      );
      final recording = _RecordingPackageFileService(
        apiClient,
        onAppxInstall: (path) async =>
            path == xamlX64.path ? throw _psError('0x80073D06') : ProcessResult(0, 0, '', ''),
      );
      final Result<IMap<String, ProcessResult>> reinstall = await _service(
        apiClient,
        fileService: recording,
        appxRepository: appx,
      ).install(downloads: {xamlX64, terminal}.lock, skipInstalled: false);

      expect(reinstall, isA<Success<IMap<String, ProcessResult>>>());
      expect(recording.appxInstallPaths, [xamlX64.path, terminal.path]);

      final Result<IMap<String, ProcessResult>> forcedMainDowngrade = await _service(
        apiClient,
        fileService: _RecordingPackageFileService(
          apiClient,
          onAppxInstall: (_) async => throw _psError('0x80073D06'),
        ),
        appxRepository: appx,
      ).install(downloads: {terminal}.lock, skipInstalled: false);

      expect(forcedMainDowngrade, isA<Failure<IMap<String, ProcessResult>>>());
    });
  });
}

final class _MockApiClient() extends Mock implements ApiClient;

Result<Response<dynamic>> _response({Object? data, int statusCode = 200}) {
  return Result<Response<dynamic>>.success(
    Response<dynamic>(requestOptions: RequestOptions(), statusCode: statusCode, data: data),
  );
}

Map<String, Object?> _uwpProductJson({String? wuCategoryId = 'category-id'}) {
  return <String, Object?>{
    'ExpiryUtc': DateTime.now().add(const Duration(minutes: 5)).toIso8601String(),
    'Payload': <String, Object?>{
      'Skus': <Object?>[
        <String, Object?>{
          'SkuType': 'full',
          'FulfillmentData': jsonEncode(<String, Object?>{'WuCategoryId': wuCategoryId}),
        },
      ],
    },
  };
}

final class _FakeStoreRepository(final Map<String, Set<PackageInfo>> _packagesById)
    extends StoreRepository {
  static const String _downloadUrl = 'https://example.test/package.appx';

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
  }) async => const .empty();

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
  }) async {
    return (_packagesById[productId] ?? <PackageInfo>{}).lock;
  }

  @override
  Future<String> getPackageDownloadUrl({
    required PackageInfo package,
    required StoreRing ring,
  }) async {
    return package.uri.isEmpty ? _downloadUrl : package.uri;
  }
}

final class _FakeUwpXmlParser() extends UwpXmlParser {
  @override
  String parseCookieResponse(String xmlString) => 'cookie';

  @override
  String parseDownloadUrl(String xmlString, [String? digest]) {
    return 'https://example.test/session.appx';
  }
}

/// Intercepts install calls without executing real processes.
final class _RecordingPackageFileService(
  super.api, {
  final Future<ProcessResult> Function(String path)? onAppxInstall,
  final bool digestValid = true,
}) extends PackageFileService {
  final win32InstallPaths = <String>[];
  final appxInstallPaths = <String>[];

  @override
  Future<bool> verifyFileDigest({
    required File file,
    required String digest,
    required String algorithm,
  }) async => digestValid;

  @override
  Future<ProcessResult> runAppxInstall(String path) async {
    appxInstallPaths.add(path);
    if (onAppxInstall case final handler?) return handler(path);
    return ProcessResult(0, 0, '', '');
  }

  @override
  Future<ProcessResult> runWin32Install(String path, List<String> args) async {
    win32InstallPaths.add(path);
    return ProcessResult(0, 0, '', '');
  }
}

UwpStoreRepository _uwpRepository(ApiClient apiClient) {
  final cache = StoreCache();
  return UwpStoreRepository(
    catalog: StoreCatalogClient(api: apiClient, cache: cache),
    edge: StoreEdgeClient(api: apiClient),
    fe3: Fe3DeliveryClient(api: apiClient, parser: const UwpXmlParser()),
    cache: cache,
  );
}

UwpStoreRepository _uwpRepositoryWithParser(ApiClient apiClient, UwpXmlParser parser) {
  final cache = StoreCache();
  return UwpStoreRepository(
    catalog: StoreCatalogClient(api: apiClient, cache: cache),
    edge: StoreEdgeClient(api: apiClient),
    fe3: Fe3DeliveryClient(api: apiClient, parser: parser),
    cache: cache,
  );
}

Win32StoreRepository _win32Repository(ApiClient apiClient) {
  final cache = StoreCache();
  return Win32StoreRepository(
    catalog: StoreCatalogClient(api: apiClient, cache: cache),
    edge: StoreEdgeClient(api: apiClient),
    cache: cache,
    xmlParser: const UwpXmlParser(),
  );
}

StoreService _service(
  ApiClient apiClient, {
  StoreRepository? uwpRepository,
  StoreRepository? win32Repository,
  PackageFileService? fileService,
  AppxRepository? appxRepository,
}) => StoreService(
  uwpRepository: uwpRepository ?? _FakeStoreRepository(<String, Set<PackageInfo>>{}),
  win32Repository: win32Repository ?? _FakeStoreRepository(<String, Set<PackageInfo>>{}),
  fileService: fileService ?? PackageFileService(apiClient),
  appxRepository: appxRepository,
);

StorePackageFileDownload _uwpDownload({
  required String id,
  required String moniker,
  required bool isDependency,
  String arch = 'x64',
  String? digest,
}) {
  final ext = isDependency ? 'appx' : 'msixbundle';
  final folder = isDependency ? r'C:\temp\Dependencies' : r'C:\temp';
  return StorePackageFileDownload(
    downloadId: '9N0DX20HK701',
    ring: .releasePreview,
    appType: .uwp,
    package: PackageInfo(
      id: id,
      isDependency: isDependency,
      uri: '',
      arch: arch,
      fileModel: FileModel(
        fileName: moniker,
        fileType: ext,
        packageFullName: moniker,
        digest: digest,
        digestAlgorithm: digest == null ? null : 'SHA256',
      ),
    ),
    path: '$folder\\$moniker.$ext',
    bytes: 100,
  );
}

PackageIdentityModel _frameworkRow(String fullName) {
  final [String name, _, _, _, ..., String publisherId] = fullName.split('_');
  return PackageIdentityModel(
    fullName: fullName,
    name: name,
    familyName: '${name}_$publisherId',
    publisherId: publisherId,
    isFramework: true,
  );
}

ProcessException _psError(String hresult) =>
    ProcessException('powershell.exe', const [], 'Deployment failed with HRESULT: $hresult', 1);

PackageInfo _sharedPackage({
  String id = 'package',
  String fileName = 'shared',
  required String digest,
  required int size,
  String arch = 'x64',
}) {
  return PackageInfo(
    id: id,
    isDependency: true,
    uri: 'https://example.test/$fileName.appx',
    arch: arch,
    fileModel: FileModel(
      fileName: fileName,
      fileType: 'appx',
      digest: digest,
      digestAlgorithm: 'SHA256',
      size: size,
    ),
  );
}

PackageInfo _mainPackage({
  required String id,
  required String fileName,
  required String digest,
  required int size,
  String arch = 'x64',
}) {
  return PackageInfo(
    id: id,
    isDependency: false,
    uri: 'https://example.test/$fileName.appx',
    arch: arch,
    fileModel: FileModel(
      fileName: fileName,
      fileType: 'appx',
      digest: digest,
      digestAlgorithm: 'SHA256',
      size: size,
    ),
  );
}

PackageInfo _win32Package() {
  return const PackageInfo(
    id: 'XPTEST',
    isDependency: false,
    uri: 'https://example.test/app.exe',
    arch: 'x64',
    fileModel: FileModel(
      fileName: 'app.exe',
      fileType: 'exe',
      digest: 'digest',
      digestAlgorithm: 'SHA256',
    ),
  );
}

const String _uwpPackageXml = '''
<Root>
  <SyncUpdatesResult>
    <ExtendedUpdateInfo>
      <Updates>
        <Update>
          <ID>update-id</ID>
          <Xml>
            <Files>
              <File FileName="package.appx" Digest="sha1-digest" DigestAlgorithm="SHA1" Size="10" Modified="2024-03-29T23:22:35.0330032Z" InstallerSpecificIdentifier="Microsoft.App_1.0.0.0_x64__test">
                <AdditionalDigest Algorithm="SHA256">sha256-digest</AdditionalDigest>
              </File>
            </Files>
            <ExtendedProperties IsAppxFramework="true" PackageIdentityName="Microsoft.App" />
          </Xml>
        </Update>
      </Updates>
    </ExtendedUpdateInfo>
    <NewUpdates>
      <UpdateInfo>
        <ID>update-id</ID>
        <Xml>
          <UpdateIdentity UpdateID="download-id" RevisionNumber="1" />
          <ApplicabilityRules>
            <Metadata>
              <AppxPackageMetadata>
                <AppxMetadata PackageMoniker="Microsoft.App_1.0.0.0_x64__test" />
              </AppxPackageMetadata>
            </Metadata>
          </ApplicabilityRules>
        </Xml>
      </UpdateInfo>
    </NewUpdates>
  </SyncUpdatesResult>
</Root>
''';

final Map<String, Object?> _win32ManifestJson = <String, Object?>{
  'Data': <String, Object?>{
    'Versions': <Object?>[
      <String, Object?>{
        'Installers': <Object?>[
          <String, Object?>{
            'InstallerSha256': 'FEEDFACE',
            'InstallerUrl': 'https://example.test/manifest.msi',
            'InstallerLocale': 'en-US',
            'InstallerSwitches': <String, Object?>{'Silent': '/silent'},
            'Architecture': 'x64',
            'InstallerType': 'msi',
          },
        ],
      },
    ],
  },
};

final Map<String, Object?> _win32DetailsJson = <String, Object?>{
  'productId': 'XPTEST',
  'installer': <String, Object?>{
    'architectures': <String, Object?>{
      'x64': <String, Object?>{
        'sourceUri': 'https://example.test/app.exe',
        'args': '/quiet',
        'hash': 'ABCDEF',
      },
    },
  },
};
