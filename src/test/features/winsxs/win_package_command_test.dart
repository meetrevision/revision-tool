import 'package:args/args.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:revitool/features/winsxs/presentation/win_package_command.dart';
import 'package:riverpod/riverpod.dart';

void main() {
  group('WindowsPackageCommand argParser', () {
    late ProviderContainer container;
    late WindowsPackageCommand command;

    setUp(() {
      container = ProviderContainer();
      command = WindowsPackageCommand(container: container);
    });

    tearDown(() {
      container.dispose();
    });

    test('registers package-only flag as non-negatable', () {
      expect(
        command.argParser.options['package-only'],
        isA<Option>()
            .having((o) => o.isFlag, 'isFlag', isTrue)
            .having((o) => o.negatable, 'negatable', isFalse),
      );
    });

    test('parses --uninstall ai-removal with --package-only', () {
      final ArgResults results = command.argParser.parse([
        '--uninstall',
        'ai-removal',
        '--package-only',
      ]);
      expect(results['uninstall'], equals('ai-removal'));
      expect(results['package-only'], isTrue);
    });

    test('defaults --package-only to false when omitted', () {
      final ArgResults results = command.argParser.parse(['--uninstall', 'ai-removal']);
      expect(results['uninstall'], equals('ai-removal'));
      expect(results['package-only'], isFalse);
    });

    test('parses --uninstall xbox-removal with --package-only', () {
      final ArgResults results = command.argParser.parse([
        '--uninstall',
        'xbox-removal',
        '--package-only',
      ]);
      expect(results['uninstall'], equals('xbox-removal'));
      expect(results['package-only'], isTrue);
    });
  });
}
