import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:riverpod/riverpod.dart';

import '../../../core/error/result.dart';
import '../../../utils.dart';
import 'win_package_providers.dart';

class WindowsPackageCommand({required final ProviderContainer _container}) extends Command<void> {
  this {
    final Set<String> allowedList = WinPackageType.values.map((e) => e.cliKey).toSet();

    argParser.addOption('download', help: 'Downloads a package', allowed: allowedList);
    argParser.addOption(
      'download-path',
      help: 'Custom download path for packages',
      defaultsTo: WinPackageService.cabPath,
    );
    argParser.addOption('install', help: 'Install a package', allowed: allowedList);
    argParser.addOption('uninstall', help: 'Uninstall a package', allowed: allowedList);
    argParser.addFlag('force', help: 'Reinstall even when the installed version is current');
    argParser.addFlag(
      'package-only',
      negatable: false,
      help: 'Uninstall only the package without restoring features or apps',
    );
  }

  static const tag = 'Windows Package';

  @override
  String get description => '[$tag] Manage ReviOS WinSxS removal packages';

  @override
  String get name => 'winpackage';

  @override
  FutureOr<void> run() async {
    final String? downloadOption = argResults?.option('download');
    final String? installOption = argResults?.option('install');
    final String? uninstallOption = argResults?.option('uninstall');
    final String? downloadPath = argResults?.option('download-path');
    final bool force = argResults?.flag('force') ?? false;
    final bool packageOnly = argResults?.flag('package-only') ?? false;

    final String? cliKey = downloadOption ?? installOption ?? uninstallOption;
    if (cliKey == null) {
      logger.e('$name: No valid options provided. Use --help for usage information.');
      exit(0);
    }

    if (packageOnly && uninstallOption == null) {
      logger.e('$name: The --package-only flag can only be used with --uninstall.');
      exit(1);
    }

    final WinPackageType type = WinPackageType.byCliKey(cliKey);
    final WinPackageService service = _container.read(winPackageServiceProvider(type));

    try {
      final Result<Object?> result = switch ((downloadOption, installOption)) {
        (final _?, _) => await service.download(path: downloadPath),
        (_, final _?) => await service.install(force: force),
        _ => await service.uninstall(packageOnly: packageOnly),
      };
      result.when(
        success: (Object? value) {
          if (value case DownloadedPackage(:final path)) {
            stdout.writeln(path);
          }
        },
        failure: (e) => throw e,
      );
    } catch (e) {
      logger.e(
        '$name: Operation failed for package=$cliKey',
        error: e,
        stackTrace: StackTrace.current,
      );
      exit(1);
    }
    exit(0);
  }
}
