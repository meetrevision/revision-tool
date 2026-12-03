import 'package_info.dart';

final class const PackageVersion(
  final int major,
  final int minor,
  final int build,
  final int revision,
) implements Comparable<PackageVersion> {
  static const _partCount = 4;

  static PackageVersion? tryParse(String version) {
    final List<int?> parts = version.trim().split('.').map(int.tryParse).toList();
    if (parts.length > _partCount || parts.contains(null)) return null;
    final List<int> padded = [...parts.nonNulls, for (var i = parts.length; i < _partCount; i++) 0];
    return PackageVersion(padded[0], padded[1], padded[2], padded[3]);
  }

  static PackageVersion? fromPackageName(String name) => PackageMoniker.tryParse(name)?.version;

  @override
  int compareTo(PackageVersion other) {
    for (final (mine, theirs) in [
      (major, other.major),
      (minor, other.minor),
      (build, other.build),
      (revision, other.revision),
    ]) {
      if (mine != theirs) return mine.compareTo(theirs);
    }
    return 0;
  }

  bool operator >(PackageVersion other) => compareTo(other) > 0;

  bool operator >=(PackageVersion other) => compareTo(other) >= 0;

  @override
  String toString() => '$major.$minor.$build.$revision';
}

final class const PackageMoniker({
  required final String name,
  required final PackageVersion version,
  required final String architecture,
  required final String publisherId,
}) {
  static final _ext = RegExp(r'\.(?:e?(?:appx|msix)(?:bundle)?)$', caseSensitive: false);

  String get familyName => '${name}_$publisherId';

  static PackageMoniker? tryParse(String raw) =>
      switch (raw.trim().replaceFirst(_ext, '').split('_')) {
        [final String name, final String ver, final String arch, _, ..., final String pub]
            when name.isNotEmpty && arch.isNotEmpty && pub.isNotEmpty =>
          switch (PackageVersion.tryParse(ver)) {
            final PackageVersion version => PackageMoniker(
              name: name,
              version: version,
              architecture: arch,
              publisherId: pub,
            ),
            null => null,
          },
        _ => null,
      };

  bool isSameFamily(String otherFamilyName) =>
      familyName.toLowerCase() == otherFamilyName.toLowerCase();

  bool satisfies(PackageMoniker required) {
    final String requiredArch = required.architecture.toLowerCase();
    return isSameFamily(required.familyName) &&
        (requiredArch == 'neutral' || architecture.toLowerCase() == requiredArch) &&
        version >= required.version;
  }
}

PackageVersion? latestPackageVersion(Iterable<PackageInfo> packages, {required String familyName}) {
  PackageVersion? latest;
  for (final package in packages) {
    if (package.isDependency) continue;
    final PackageMoniker? moniker = .tryParse(package.fileModel?.fileName ?? '');
    if (moniker != null &&
        moniker.isSameFamily(familyName) &&
        (latest == null || moniker.version > latest)) {
      latest = moniker.version;
    }
  }
  return latest;
}
