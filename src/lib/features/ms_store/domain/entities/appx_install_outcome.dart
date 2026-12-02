/// Result of one `Add-AppxPackage` transaction.
///
/// Windows reports package problems through an HRESULT, not an exit code, and
/// some of those HRESULTs are not failures at all. Carrying the code as data
/// lets the caller decide instead of unwinding the whole install batch.
final class const AppxInstallOutcome({
  required final bool ok,
  required final String hresult,
  final String message = '',
}) {
  /// A package that is registered and usable.
  static const AppxInstallOutcome success = AppxInstallOutcome(ok: true, hresult: noError);

  /// A package Windows refused to install, with the reason it gave.
  static AppxInstallOutcome failure({required String hresult, String message = ''}) {
    return AppxInstallOutcome(ok: false, hresult: hresult, message: message);
  }

  /// `S_OK`. Present so callers never have to hardcode it.
  static const String noError = '0x00000000';

  /// `ERROR_INSTALL_PACKAGE_DOWNGRADE`. A higher version of the package is
  /// already installed. For a dependency that satisfies the requirement, and
  /// for an app that is already present at a newer build, this is not a fault.
  static const String hresultDowngrade = '0x80073D06';

  /// `ERROR_INSTALL_PACKAGE_ALREADY_EXISTS`. The exact package is registered.
  static const String hresultAlreadyInstalled = '0x80073CFB';

  /// Whether the package is present at a version that already satisfies the
  /// request. Windows refused to *install* it, which is the desired end state.
  bool get isAlreadySatisfied => hresult == hresultDowngrade || hresult == hresultAlreadyInstalled;

  @override
  String toString() => ok ? 'AppxInstallOutcome.ok()' : 'AppxInstallOutcome($hresult: $message)';
}
