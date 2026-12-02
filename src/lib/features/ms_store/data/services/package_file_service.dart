import 'dart:convert';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:process_run/shell_run.dart';
import 'package:riverpod/riverpod.dart';

import '../../../../core/error/result.dart';
import '../../../../core/network/api_client.dart';
import '../../../../utils.dart';
import '../../domain/entities/appx_install_outcome.dart';
import '../../domain/entities/store_enums.dart';

final storePackageFileServiceProvider = Provider<PackageFileService>((ref) {
  return PackageFileService(ref.read(apiClientProvider));
});

/// Service for file system operations related to MS Store packages.
class const PackageFileService(final ApiClient _api) {
  static final String _storeFolder = '${Directory.systemTemp.path}\\Revision-Tool\\MSStore';

  String downloadPath(String downloadId, StoreRing ring) {
    return '$_storeFolder\\$downloadId\\${ring.value}';
  }

  Future<Result<void>> download(
    String url,
    String path, {
    void Function(int count, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    final file = File(path);
    final Directory dir = file.parent;

    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }

    final Result<Response<dynamic>> result = await _api.downloadFile(
      Uri.parse(url),
      path,
      onReceiveProgress: onProgress,
      cancelToken: cancelToken,
    );

    return result.when(success: (_) => const .success(null), failure: Result<void>.failure);
  }

  /// Whether an interrupted (e.g. paused) download of [path] can be resumed.
  bool hasPartialDownload(String path) => File(ApiClient.partialPathFor(path)).existsSync();

  /// Deletes the partial file of an interrupted download of [path], if any.
  Future<void> discardPartialDownload(String path) async {
    final file = File(ApiClient.partialPathFor(path));
    try {
      if (file.existsSync()) await file.delete();
    } on FileSystemException {
      // Still open by an in-flight request; that request cleans it up.
    }
  }

  /// Deletes the root temporary store folder
  Future<void> cleanup() async {
    final dir = Directory(_storeFolder);
    if (dir.existsSync()) {
      await dir.delete(recursive: true);
    }
  }

  /// Installs an AppX package, resolving [dependencies] in the same
  /// transaction.
  ///
  /// Windows decides which dependencies are actually needed: one already
  /// present at an equal or higher version is skipped instead of attempted, so
  /// a newer shared framework (`Microsoft.UI.Xaml`, VCLibs) installed by
  /// another app cannot fail the install with `0x80073D06`.
  ///
  /// Never throws on a Windows-side failure - the HRESULT comes back as data
  /// so one bad package cannot abort a batch. See [AppxInstallOutcome].
  Future<AppxInstallOutcome> installAppx({
    required String path,
    List<String> dependencies = const [],
  }) async {
    final String quotedPath = _psQuote(path);
    final depList = dependencies.isEmpty
        ? r'$deps = @()'
        : '\$deps = @(${dependencies.map((d) => "'${_psQuote(d)}'").join(',')})';

    const template = r'''
$ErrorActionPreference = 'Stop'
$main = '__MAIN__'
__DEPS__
try {
  if ($deps.Count -gt 0) {
    Add-AppxPackage -Path $main -DependencyPath $deps -ForceApplicationShutdown -ErrorAction Stop
  } else {
    Add-AppxPackage -Path $main -ForceApplicationShutdown -ErrorAction Stop
  }
  Write-Output "REVI`tOK`t0x00000000`t"
} catch {
  $m = [string]$_.Exception.Message
  $m = ($m -replace '[\r\n\t]+', ' ').Trim()
  if ($m -match '0x([0-9A-Fa-f]{8})') {
    $hr = '0x' + $matches[1].ToUpper()
  } elseif ($_.Exception.HResult -ne 0) {
    $hr = ('0x{0:X8}' -f $_.Exception.HResult)
  } else {
    $hr = '0x00000000'
  }
  Write-Output "REVI`tFAIL`t$hr`t$m"
}
exit 0
''';
    final String script = template
        .replaceFirst('__MAIN__', quotedPath)
        .replaceFirst('__DEPS__', depList);

    // Encoded so paths and messages cannot break out of the command line, and
    // never throwing because the script always exits 0.
    final ProcessResult result = await runPSCommand(
      script,
      encodedCommand: true,
      throwOnError: false,
      loggerInfoOutput: false,
    );

    final String line = result.stdout
        .toString()
        .split(RegExp(r'\r?\n'))
        .map((l) => l.trim())
        .firstWhere((l) => l.startsWith('REVI\t'), orElse: () => '');

    if (line.isEmpty) {
      return AppxInstallOutcome.failure(
        hresult: AppxInstallOutcome.noError,
        message: 'Add-AppxPackage produced no result: ${result.stdout} ${result.stderr}'.trim(),
      );
    }

    final List<String> parts = line.split('\t');
    if (parts.length > 1 && parts[1] == 'OK') return AppxInstallOutcome.success;

    return AppxInstallOutcome.failure(
      hresult: parts.length > 2 ? parts[2] : AppxInstallOutcome.noError,
      message: parts.length > 3 ? parts.sublist(3).join(' ') : '',
    );
  }

  /// Packages named [packageName] that are registered for the current user,
  /// newest first, as `(version, architecture)`.
  ///
  /// Architecture matters: Windows Update can push a newer x64 framework while
  /// leaving x86 behind, and skipping the x86 copy on the strength of the x64
  /// version would leave the app without its x86 dependency.
  ///
  /// Empty when the package is absent, when the name is not a valid identity,
  /// or when Windows refuses the query. Callers treat empty as "nothing to
  /// compare against" and let the install decide.
  Future<List<({String version, String architecture})>> installedPackages(
    String packageName,
  ) async {
    if (packageName.isEmpty) return const [];

    const template = r'''
$ErrorActionPreference = 'SilentlyContinue'
Get-AppxPackage -Name '__NAME__' |
  Sort-Object Version -Descending |
  ForEach-Object { "$($_.Version)`t$($_.Architecture)" }
exit 0
''';
    final String script = template.replaceFirst('__NAME__', _psQuote(packageName));

    final ProcessResult result = await runPSCommand(
      script,
      encodedCommand: true,
      throwOnError: false,
      loggerInfoOutput: false,
    );

    final packages = <({String version, String architecture})>[];
    for (final String line in result.stdout.toString().split(RegExp(r'\r?\n'))) {
      final List<String> parts = line.trim().split('\t');
      if (parts.length != 2) continue;
      final String version = parts[0].trim();
      if (!RegExp(r'^\d+(\.\d+){1,3}$').hasMatch(version)) continue;
      packages.add((version: version, architecture: parts[1].trim().toLowerCase()));
    }
    return packages;
  }

  /// Escapes a value for a single-quoted PowerShell string literal.
  String _psQuote(String value) =>
      value.replaceAll("'", "''").replaceAll('\r', ' ').replaceAll('\n', ' ');

  /// Installs a Win32 (exe/msi) package with optional silent arguments
  Future<ProcessResult> runWin32Install(String path, List<String> args) async {
    return runExecutableArguments(path, args, verbose: true);
  }

  /// Verifies Store API digests.
  /// UWP payloads may expose SHA1 as `Digest` and SHA256 as `AdditionalDigest`.
  Future<bool> verifyFileDigest({
    required File file,
    required String digest,
    required String algorithm,
  }) async {
    final String expected = digest.trim();
    if (expected.isEmpty) return false;

    final Digest actualDigest;
    switch (algorithm.toUpperCase().trim()) {
      case 'SHA1':
        actualDigest = await sha1.bind(file.openRead()).first;
      case 'SHA256':
        actualDigest = await sha256.bind(file.openRead()).first;
      default:
        return false;
    }

    final bool isHexDigest = RegExp(r'^([0-9a-fA-F]{40}|[0-9a-fA-F]{64})$').hasMatch(expected);
    if (isHexDigest) {
      // Win32 Store API hashes are already decoded SHA256 hex strings.
      return actualDigest.toString().toLowerCase() == expected.toLowerCase();
    }

    try {
      return const ListEquality<int>().equals(
        actualDigest.bytes,
        base64.decode(base64.normalize(expected)),
      );
    } on FormatException {
      return false;
    }
  }
}
