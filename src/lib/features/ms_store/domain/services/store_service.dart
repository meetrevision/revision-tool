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
import '../../data/repositories/ms_store_repository.dart';
import '../../data/services/package_file_service.dart';

import '../entities/appx_install_outcome.dart';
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
  );
});

final class const StoreService({
  required final StoreRepository _uwpRepository,
  required final StoreRepository _win32Repository,
  required final PackageFileService _fileService,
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
        var cacheHit = false;
        final cachedFile = File(storedPath);
        if (cachedFile.existsSync()) {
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
            cacheHit = true;
            _trackDownloadedFile(storedPath);
          }
        }
        if (cacheHit) {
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

  /// Installs a mixed set of downloads.
  ///
  /// UWP packages are installed as main-plus-dependencies in one transaction
  /// per app, and a dependency already present at an equal or newer version is
  /// skipped before Windows is asked to install it. That is the condition that
  /// used to fail with `0x80073D06` and abort the rest of the batch.
  ///
  /// A package-level failure is recorded in the result map instead of being
  /// thrown, so later packages still install. [ProcessResult.exitCode] is 0
  /// only when the package is present and usable.
  Future<Result<IMap<String, ProcessResult>>> install({
    required ISet<StorePackageFileDownload> downloads,
  }) async {
    return run(() async {
      if (downloads.isEmpty) {
        throw ArgumentError.value(downloads, 'downloads', 'Must not be empty');
      }

      // Mutable buffer, locked into an IMap once at the end: one O(n) build
      // instead of an n-deep unflushed chain of `IMap.add` nodes.
      final results = <String, ProcessResult>{};

      // A shared dependency can appear in more than one product's download
      // set; hash it once.
      final digests = <String, bool>{};
      final installedCache = <String, List<({String version, String architecture})>>{};

      // Dependencies this run actually installed, in order: the files handed to
      // each app transaction. A dependency Windows declined as a downgrade is
      // already registered at a higher version, and re-offering the older file
      // would make the transaction fail the same way.
      final provided = <String>{};

      final IList<StorePackageFileDownload> win32 = downloads
          .where((d) => d.appType == .win32)
          .toIList();
      final IList<StorePackageFileDownload> uwpDependencies = downloads
          .where((d) => d.appType == .uwp && d.package.isDependency)
          .toIList();
      final IList<StorePackageFileDownload> uwpApps = downloads
          .where((d) => d.appType == .uwp && !d.package.isDependency)
          .toIList();

      // Win32 installers are independent of the AppX graph, so they run first
      // and a failing AppX cannot leave them uninstalled.
      for (final download in win32) {
        final PackageInfo package = download.package;
        if (!await _verifyDigest(download, digests)) {
          results[package.id] = _failure('Hash verification failed for ${package.progressName}');
          continue;
        }
        try {
          final ProcessResult result = await _fileService.runWin32Install(
            File(download.path).path,
            package.commandLines?.split(' ') ?? const [],
          );
          results[package.id] = result;
          if (result.exitCode == 0) _unlockFile(download.path);
        } on Exception catch (error) {
          logger.e('win32 install failed: ${package.progressName}', error: error);
          results[package.id] = _failure(error.toString());
        }
      }

      for (final download in uwpDependencies) {
        final PackageInfo package = download.package;
        if (!await _verifyDigest(download, digests)) {
          results[package.id] = _failure('Hash verification failed for ${package.progressName}');
          continue;
        }

        // Skip what Windows would reject anyway: an equal or newer build of
        // the same framework is already registered for the same architecture,
        // usually pulled in by Windows Update or another Store app. Comparing
        // per architecture matters - Windows Update can push a newer x64
        // framework while the x86 copy is older or absent.
        final String? name = _identityNameOf(package);
        final PackageVersion? offered = PackageVersion.fromPackageName(package.progressName);
        if (name != null && offered != null) {
          final List<({String version, String architecture})> installed = installedCache[name] ??=
              await _fileService.installedPackages(name);
          final PackageVersion? current = _newestFor(installed, package.arch);
          if (current != null && current.compareTo(offered) >= 0) {
            logger.i('dependency ${package.progressName} already satisfied by $current');
            results[package.id] = _success();
            _unlockFile(download.path);
            continue;
          }
        }

        final AppxInstallOutcome outcome = await _fileService.installAppx(path: download.path);
        results[package.id] = _record(download, package, outcome);
        if (outcome.ok) provided.add(download.path);
      }

      final List<String> satisfiedDependencies = provided.toList(growable: false);

      for (final download in uwpApps) {
        final PackageInfo package = download.package;
        if (!await _verifyDigest(download, digests)) {
          results[package.id] = _failure('Hash verification failed for ${package.progressName}');
          continue;
        }

        final AppxInstallOutcome outcome = await _fileService.installAppx(
          path: download.path,
          dependencies: satisfiedDependencies,
        );
        results[package.id] = _record(download, package, outcome);
      }

      return .fromEntries(results.entries);
    });
  }

  /// Stores [outcome] as a [ProcessResult] and releases the file lock when the
  /// package ended up installed.
  ProcessResult _record(
    StorePackageFileDownload download,
    PackageInfo package,
    AppxInstallOutcome outcome,
  ) {
    if (outcome.ok) {
      _unlockFile(download.path);
      return _success();
    }

    // A newer build is already registered - the package is present, which is
    // the state the caller asked for.
    if (outcome.isAlreadySatisfied) {
      logger.w('${package.progressName}: already installed at a newer version');
      _unlockFile(download.path);
      return _success();
    }

    logger.e(
      'appx install failed: ${package.progressName} '
      'hresult=${outcome.hresult} message=${outcome.message}',
    );
    return _failure('${outcome.hresult} ${outcome.message}'.trim());
  }

  /// Verifies a package hash once per path. Packages without a published
  /// digest are let through, matching the Store behaviour.
  Future<bool> _verifyDigest(StorePackageFileDownload download, Map<String, bool> cache) async {
    final String path = File(download.path).path;
    final bool? cached = cache[path];
    if (cached != null) return cached;

    final PackageInfo package = download.package;
    if (!package.hasDigest) {
      logger.w('Hash verification unavailable for ${package.progressName}');
      return cache[path] = true;
    }

    final bool ok = await _fileService.verifyFileDigest(
      file: File(path),
      digest: package.digest!,
      algorithm: package.algorithm!,
    );
    if (ok) logger.i('Hash verified for ${package.progressName}');
    return cache[path] = ok;
  }

  /// Newest registered build of [arch] among [installed], or `null` when the
  /// framework is absent for that architecture.
  ///
  /// An empty or unknown architecture never matches: skipping a dependency on
  /// incomplete information would leave the app without a framework it needs,
  /// so the install is attempted instead and Windows has the final say.
  PackageVersion? _newestFor(List<({String version, String architecture})> installed, String arch) {
    final String wanted = arch.trim().toLowerCase();
    if (wanted.isEmpty) return null;

    PackageVersion? newest;
    for (final package in installed) {
      if (package.architecture != wanted) continue;
      final PackageVersion? version = PackageVersion.tryParse(package.version);
      if (version == null) continue;
      if (newest == null || version.compareTo(newest) > 0) newest = version;
    }
    return newest;
  }

  /// Package identity name from the moniker
  /// (`Microsoft.VCLibs.140.00.UWPDesktop_14.0.33728.0_x64__8wekyb3d8bbwe`),
  /// or `null` when the name is not part of the download.
  String? _identityNameOf(PackageInfo package) => switch (package.progressName.split('_')) {
    [final String name, _, ...] when name.isNotEmpty => name,
    _ => null,
  };

  ProcessResult _success() => ProcessResult(0, 0, '', '');

  ProcessResult _failure(String stderr) => ProcessResult(0, 1, '', stderr);

  Future<Result<void>> cleanup() => run(() async {
    releaseDownloadLocks();
    await _fileService.cleanup();
  });
}
