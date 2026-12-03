import 'dart:io';

import 'package:dio/dio.dart';
import 'package:fast_immutable_collections/fast_immutable_collections.dart';
import 'package:riverpod/riverpod.dart';

import '../../../../core/error/app_exception.dart';
import '../../../../core/error/result.dart';
import '../../../../core/extensions/int_bytes.dart';
import '../../../../core/services/win_registry_service.dart';
import '../../../../core/utils/base_service.dart';
import '../../../../utils.dart';
import '../../../appx/appx.dart';
import '../../data/repositories/ms_store_repository.dart';
import '../../data/services/package_file_service.dart';
import '../entities/package_info.dart';
import '../entities/package_version.dart';
import '../entities/product_details.dart';
import '../entities/search_product.dart';
import '../entities/store_download_info.dart';
import '../entities/store_enums.dart';

final _punctuationRegex = RegExp(r'[^A-Za-z0-9,]'); // remove all punctuation except commas

final storeServiceProvider = Provider<StoreService>((ref) {
  return StoreService(
    uwpRepository: ref.read(uwpStoreRepositoryProvider),
    win32Repository: ref.read(win32StoreRepositoryProvider),
    fileService: ref.read(storePackageFileServiceProvider),
    appxRepository: ref.read(appxRepositoryProvider),
  );
});

final class const StoreService({
  required final StoreRepository _uwpRepository,
  required final StoreRepository _win32Repository,
  required final PackageFileService _fileService,
  final AppxRepository? _appxRepository,
}) with BaseService {
  static final _locks = <String, RandomAccessFile>{};

  /// Pass to [CancelToken.cancel] to pause a [download] rather than cancel it:
  /// partially downloaded files are then kept so the next [download] call with
  /// the same packages resumes them instead of starting over.
  static const Object pauseReason = #storeDownloadPaused;

  /// Final paths whose partial files were kept by a pause, so a later cancel
  /// can discard them via [discardPartialDownloads].
  static final _pausedPartials = <String>{};

  /// Cached arch index per package set. First lookup counts in O(n),
  /// repeat lookups on the same ISet instance hit the cache in O(1).
  static final _archCounts = CacheKey<ISet<PackageInfo>, Map<String, int>>((packages) {
    final counts = <String, int>{};
    for (final p in packages) {
      final String arch = p.arch.toLowerCase();
      counts[arch] = (counts[arch] ?? 0) + 1;
    }
    return counts;
  });

  @override
  ErrorMapper get errorMapper => (error, stackTrace) {
    if (error is AppException) return error;
    return UnexpectedNetworkException(cause: error);
  };

  @override
  String get logTag => 'StoreService';

  void _lockFile(String path) {
    if (_locks.containsKey(path)) return;
    final file = File(path);
    // Skip lock if file not on disk (e.g. mocked download in tests).
    // Real download always creates file before lock.
    if (!file.existsSync()) return;
    try {
      final RandomAccessFile lock = file.openSync();
      lock.lockSync(FileLock.blockingShared);
      _locks[path] = lock;
    } on FileSystemException {
      // Lock failed, ignore. File may be missing or locked elsewhere.
      return;
    }
  }

  void _unlockFile(String path) {
    final RandomAccessFile? lock = _locks.remove(path);
    if (lock == null) return;
    try {
      lock.unlockSync();
    } finally {
      lock.closeSync();
    }
  }

  /// Releases locks held for download-only flows, cancel, or cleanup.
  void releaseDownloadLocks() {
    // Copy keys first: _unlockFile mutates _locks during iteration.
    _locks.keys.toIList().forEach(_unlockFile);
  }

  void _trackDownloadedFile(String path) => _lockFile(path);

  static bool _isPaused(CancelToken token) => token.cancelError?.error == pauseReason;

  /// Deletes partial files kept by a paused [download]. Call when the paused
  /// download is cancelled for good.
  Future<void> discardPartialDownloads() async {
    final IList<String> paths = _pausedPartials.toIList();
    _pausedPartials.clear();
    for (final path in paths) {
      await _fileService.discardPartialDownload(path);
    }
  }

  Future<Result<IList<SearchProduct>>> searchProducts(String query) => run(() async {
    final IList<SearchProduct> results = await _uwpRepository.searchProducts(query);
    return results.where((p) => p.displayPrice == 'Free').toIList();
  });

  Future<Result<ProductDetails>> getProductDetails(String productId) async {
    return run(() {
      if (productId.isEmpty) {
        throw ArgumentError.value(productId, 'productId', 'Must not be empty');
      }

      productId = productId.replaceAll(_punctuationRegex, '');

      productId = productId.split(',').first.trim();
      if (StoreAppType.fromProductId(productId) == null) {
        throw ArgumentError.value(productId, 'productId', 'Unknown product ID');
      }
      return _win32Repository.getProductDetails(productId);
    });
  }

  Future<Result<String?>> getPackageFamilyName(String productId) => run(() async {
    final String id = productId.toUpperCase();
    if (StoreAppType.fromProductId(id) != .uwp) return null;
    return _uwpRepository.getPackageFamilyName(id);
  });

  Future<Result<bool>> isUpdateAvailable({
    required String productId,
    required String familyName,
    required String installedVersion,
    StoreRing ring = .releasePreview,
  }) => run(() async {
    final PackageVersion? installed = PackageVersion.tryParse(installedVersion);
    if (installed == null) return false;
    final ISet<PackageInfo> packages = await _uwpRepository.getPackages(
      productId: productId.toUpperCase(),
      ring: ring,
    );
    final PackageVersion? latest = latestPackageVersion(packages, familyName: familyName);
    return latest != null && latest > installed;
  });

  Future<Result<StorePackagesByProductId>> getPackages({
    required Iterable<String> productIds,
    StoreRing ring = .releasePreview,
    StoreArch arch = .auto,
  }) async {
    return run(() async {
      final Map<StoreAppType, Set<String>> idsByType = {};
      for (final String id in productIds.map((id) => id.toUpperCase())) {
        final StoreAppType? type = .fromProductId(id);
        if (type == null) continue;
        idsByType.putIfAbsent(type, () => {}).add(id);
      }

      if (idsByType.isEmpty) {
        throw const UnexpectedNetworkException(message: 'At least one product ID required');
      }

      final String resolvedArch = arch == .auto
          ? (WinRegistryService.cpuArch == 'amd64' ? 'x64' : 'arm64')
          : arch.value;

      final merged = <String, ISet<PackageInfo>>{};

      // Fetch for each type in parallel
      for (final MapEntry<StoreAppType, Set<String>> entry in idsByType.entries) {
        final StoreAppType type = entry.key;
        final StoreRepository repo = type == .uwp ? _uwpRepository : _win32Repository;

        final List<(String, ISet<PackageInfo>)> fetched = await Future.wait(
          entry.value.map((productId) async {
            final ISet<PackageInfo> all = await repo.getPackages(productId: productId, ring: ring);

            all.cached(_archCounts);
            final ISet<PackageInfo> packages = all.where((p) {
              if (arch == .all) return true;
              final String a = p.arch.toLowerCase();
              if (a == 'neutral' || a == resolvedArch) return true;
              return p.isDependency &&
                  ((resolvedArch == 'x64' && a == 'x86') ||
                      (resolvedArch == 'arm64' && a == 'arm'));
            }).toISet();

            if (packages.isEmpty) {
              throw UnexpectedNetworkException(
                cause: Exception('No matching packages for $productId arch=${arch.value}'),
              );
            }
            return (productId, packages);
          }),
        );
        for (final (productId, packages) in fetched) {
          merged[productId] = packages;
        }
      }
      return .fromEntries(merged.entries);
    });
  }

  Future<Result<ISet<StorePackageFileDownload>>> download({
    required StoreRing ring,
    required IMap<String, Iterable<PackageInfo>> packagesByProductId,
    required void Function(StorePackageDownloadProgress) onProgress,
    required CancelToken cancelToken,
    String? downloadPath,
    bool skipInstalled = false,
  }) async {
    return run(() async {
      if (downloadPath != null && downloadPath.isNotEmpty) {
        final dir = Directory(downloadPath);
        if (!dir.existsSync()) dir.createSync(recursive: true);
      }

      // Flatten once into an immutable set; iteration is allocation-free after.
      final ISet<({PackageInfo package, String productId})> flat = packagesByProductId.entries
          .expand(
            (entry) => entry.value.map((pkg) => (package: pkg, productId: entry.key.toUpperCase())),
          )
          .toISet();

      final String downloadId = packagesByProductId.keys.length == 1
          ? packagesByProductId.keys.first.toUpperCase()
          : DateTime.now().millisecondsSinceEpoch.toString();

      final int totalPackages = flat.length;
      final int totalBytes = flat.fold<int>(0, (s, e) => s + e.package.expectedBytes);
      var downloadedBytes = 0;
      var completedCount = 0;

      final downloads = <StorePackageFileDownload>{};
      if (cancelToken.isCancelled) return downloads.lock;

      for (final item in flat) {
        if (cancelToken.isCancelled) return downloads.lock;

        final PackageInfo package = item.package;
        final String productId = item.productId;
        final StoreAppType type = StoreAppType.fromProductId(productId)!;

        var skipDownload = false;
        if (skipInstalled && type == .uwp && await _isInstalledAtOrAbove(package.progressName)) {
          logger.i('Skipping download for ${package.progressName}: equal or newer installed');
          downloads.add(
            StorePackageFileDownload(
              downloadId: downloadId,
              ring: ring,
              appType: type,
              package: package,
              path: '',
              bytes: 0,
              alreadyInstalled: true,
            ),
          );
          skipDownload = true;
        }

        // Build local path
        final String tempDir = downloadPath ?? _fileService.downloadPath(downloadId, ring);
        final String fileName = package.downloadName;
        var storedPath = package.isDependency
            ? '$tempDir\\Dependencies\\$fileName'
            : '$tempDir\\$fileName';
        if (!fileName.endsWith('.${package.fileExt}')) {
          storedPath += '.${package.fileExt}';
        }

        // Use cache if valid
        final cachedFile = File(storedPath);
        if (!skipDownload && cachedFile.existsSync()) {
          final bool valid = package.hasDigest
              ? await _fileService.verifyFileDigest(
                  file: cachedFile,
                  digest: package.digest!,
                  algorithm: package.algorithm!,
                )
              : package.expectedBytes <= 0 || cachedFile.lengthSync() == package.expectedBytes;
          if (valid) {
            downloads.add(
              StorePackageFileDownload(
                downloadId: downloadId,
                ring: ring,
                appType: type,
                package: package,
                path: storedPath,
                bytes: package.expectedBytes,
              ),
            );
            skipDownload = true;
            _trackDownloadedFile(storedPath);
          }
        }
        if (skipDownload) {
          completedCount++;
          downloadedBytes += package.expectedBytes;
          onProgress(
            StorePackageDownloadProgress(
              fileName: package.progressName,
              fileProgress: 1.0,
              completedCount: completedCount,
              totalCount: totalPackages,
              downloadedBytes: totalBytes > 0
                  ? downloadedBytes.clampBytes(totalBytes)
                  : downloadedBytes,
              totalBytes: totalBytes > 0 ? totalBytes : package.expectedBytes,
            ),
          );
          continue;
        }

        if (cancelToken.isCancelled) throw const CancelledRequestException();

        // Get download URL using the correct repository
        final String url = switch (type) {
          .uwp => await _uwpRepository.getPackageDownloadUrl(package: package, ring: ring),
          .win32 => await _win32Repository.getPackageDownloadUrl(package: package, ring: ring),
        };
        if (cancelToken.isCancelled) throw const CancelledRequestException();

        // Download with progress. Resumes from a partial file left by a pause.
        _pausedPartials.remove(storedPath);
        final bool resuming = _fileService.hasPartialDownload(storedPath);
        var lastCount = 0;
        int lastTotal = package.expectedBytes;
        Future<Result<void>> downloadFile() => _fileService.download(
          url,
          storedPath,
          cancelToken: cancelToken,
          onProgress: (count, total) {
            if (cancelToken.isCancelled) return;
            final int resolvedTotal = total > 0 ? total : package.expectedBytes;
            if (resolvedTotal <= 0) return;
            lastCount = count;
            lastTotal = resolvedTotal;
            onProgress(
              StorePackageDownloadProgress(
                fileName: package.progressName,
                fileProgress: count / resolvedTotal,
                completedCount: completedCount,
                totalCount: totalPackages,
                downloadedBytes: totalBytes > 0
                    ? (downloadedBytes + count).clampBytes(totalBytes)
                    : downloadedBytes + count,
                totalBytes: totalBytes > 0 ? totalBytes : resolvedTotal,
              ),
            );
          },
        );
        Result<void> result = await downloadFile();

        // A resumed file is stitched together from two responses; if it doesn't
        // match the published digest (e.g. the package changed in between),
        // throw it away and download it once more from scratch.
        if (result is Success &&
            resuming &&
            package.hasDigest &&
            !await _fileService.verifyFileDigest(
              file: File(storedPath),
              digest: package.digest!,
              algorithm: package.algorithm!,
            )) {
          await File(storedPath).delete();
          result = await downloadFile();
        }

        if (result is Failure) {
          final file = File(storedPath);
          if (file.existsSync()) await file.delete();
          if (_isPaused(cancelToken)) {
            _pausedPartials.add(storedPath);
          } else {
            await _fileService.discardPartialDownload(storedPath);
          }
          throw result.exception;
        }

        final download = StorePackageFileDownload(
          downloadId: downloadId,
          ring: ring,
          appType: type,
          package: package,
          path: storedPath,
          bytes: lastTotal > 0 ? lastTotal : lastCount,
        );
        downloads.add(download);
        _trackDownloadedFile(storedPath);
        completedCount++;
        downloadedBytes += download.bytes;

        onProgress(
          StorePackageDownloadProgress(
            fileName: package.progressName,
            fileProgress: 1.0,
            completedCount: completedCount,
            totalCount: totalPackages,
            downloadedBytes: totalBytes > 0
                ? downloadedBytes.clampBytes(totalBytes)
                : downloadedBytes,
            totalBytes: totalBytes > 0 ? totalBytes : download.bytes,
          ),
        );
      }
      return downloads.lock;
    });
  }

  static const _downgradeHresult = '0x80073d06';
  static final _pathSeparator = RegExp(r'[/\\]');

  static ProcessResult _okResult() => ProcessResult(0, 0, '', '');

  static bool _isDowngrade(Object error) => switch (error) {
    ProcessException(:final message) => message,
    ProcessResult(:final stderr, :final stdout) => '$stderr\n$stdout',
    _ => '$error',
  }.toLowerCase().contains(_downgradeHresult);

  Future<bool> _isInstalledAtOrAbove(String monikerText) async {
    if ((_appxRepository, PackageMoniker.tryParse(monikerText)) case (
      final repo?,
      final candidate?,
    )) {
      try {
        final List<PackageIdentityModel> rows = await repo.findForCurrentUser(
          familyName: candidate.familyName,
        );
        return rows.any((r) => PackageMoniker.tryParse(r.fullName)?.satisfies(candidate) ?? false);
      } on Object catch (error, stackTrace) {
        logger.w('Version check failed for $monikerText', error: error, stackTrace: stackTrace);
      }
    }
    return false;
  }

  bool _absorbAppxFailure(
    String name,
    Object failure, {
    required bool absorbDowngrade,
    required bool deferFailure,
    StackTrace? stackTrace,
  }) {
    if (absorbDowngrade && _isDowngrade(failure)) {
      logger.i('Skipping $name: higher version already installed');
      return true;
    }
    if (!deferFailure) return false;
    logger.w(
      'Dependency $name failed; continuing with main package',
      error: failure is ProcessResult ? failure.stderr : failure,
      stackTrace: stackTrace,
    );
    return true;
  }

  Future<void> _verifyDigest(StorePackageFileDownload download) async {
    final StorePackageFileDownload(:package, :path) = download;
    if ((package.digest, package.algorithm) case (final digest?, final algorithm?)
        when digest.isNotEmpty && algorithm.isNotEmpty) {
      final bool ok = await _fileService.verifyFileDigest(
        file: File(path),
        digest: digest,
        algorithm: algorithm,
      );
      if (!ok) throw Exception('Hash verification failed for ${package.progressName}');
      logger.i('Hash verified for ${package.progressName}');
    } else {
      logger.w('Hash verification unavailable for ${package.progressName}');
    }
  }

  Future<ProcessResult> _installAppx(
    String path, {
    required String name,
    required bool skipInstalled,
    required bool absorbDowngrade,
    required bool deferFailure,
    Future<void> Function()? verify,
  }) async {
    if (skipInstalled && await _isInstalledAtOrAbove(name)) {
      logger.i('Skipping $name: equal or newer version already installed');
      return _okResult();
    }
    if (verify case final check?) await check();

    try {
      final ProcessResult result = await _fileService.runAppxInstall(path);
      if (result.exitCode == 0) return result;
      return _absorbAppxFailure(
            name,
            result,
            absorbDowngrade: absorbDowngrade,
            deferFailure: deferFailure,
          )
          ? _okResult()
          : result;
    } on Object catch (error, stackTrace) {
      if (_absorbAppxFailure(
        name,
        error,
        absorbDowngrade: absorbDowngrade,
        deferFailure: deferFailure,
        stackTrace: stackTrace,
      )) {
        return _okResult();
      }
      rethrow;
    }
  }

  Future<Result<ProcessResult>> installAppxDependency(String path) => run(
    () => _installAppx(
      path,
      name: path.split(_pathSeparator).last,
      skipInstalled: true,
      absorbDowngrade: true,
      deferFailure: false,
    ),
  );

  /// Installs a mixed set of downloads. UWP dependencies are installed first.
  Future<Result<IMap<String, ProcessResult>>> install({
    required ISet<StorePackageFileDownload> downloads,
    bool skipInstalled = true,
  }) => run(() async {
    if (downloads.isEmpty) {
      throw ArgumentError.value(downloads, 'downloads', 'Must not be empty');
    }

    // ISet iteration preserves insertion order; concat deps-first without
    // allocating an intermediate growable List.
    final IList<StorePackageFileDownload> ordered = downloads
        .where((d) => d.appType == .uwp && d.package.isDependency)
        .followedBy(downloads.where((d) => !(d.appType == .uwp && d.package.isDependency)))
        .toIList();
    final bool hasUwpMain = ordered.any(
      (d) => d.appType == .uwp && !d.package.isDependency && !d.alreadyInstalled,
    );

    // Mutable buffer, locked into an IMap once at the end: one O(n) build
    // instead of an n-deep unflushed chain of `IMap.add` nodes.
    final results = <String, ProcessResult>{};
    for (final download in ordered) {
      final StorePackageFileDownload(:appType, :package, :path, :alreadyInstalled) = download;
      final ProcessResult installResult;
      if (alreadyInstalled) {
        installResult = _okResult();
      } else if (appType == .uwp) {
        installResult = await _installAppx(
          path,
          name: package.progressName,
          skipInstalled: skipInstalled,
          absorbDowngrade: skipInstalled || package.isDependency,
          deferFailure: package.isDependency && hasUwpMain,
          verify: () => _verifyDigest(download),
        );
      } else {
        await _verifyDigest(download);
        installResult = await _fileService.runWin32Install(
          path,
          package.commandLines?.split(' ') ?? const [],
        );
      }
      results[package.id] = installResult;
      if (installResult.exitCode == 0 && path.isNotEmpty) _unlockFile(path);
    }
    return .fromEntries(results.entries);
  });

  Future<Result<void>> cleanup() => run(() async {
    releaseDownloadLocks();
    await _fileService.cleanup();
  });
}
