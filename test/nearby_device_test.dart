import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/src/nearby_device.dart';

void main() {
  group('safeIncomingFileName', () {
    test(
      'keeps only the final path segment and replaces invalid characters',
      () {
        expect(safeIncomingFileName(r'..\folder\my:file.txt'), 'my_file.txt');
      },
    );

    test('replaces empty and reserved Windows file names', () {
      expect(safeIncomingFileName('..'), 'shared-file');
      expect(safeIncomingFileName('CON.txt'), '_CON.txt');
    });
  });

  group('safeIncomingRelativePath', () {
    final sep = Platform.pathSeparator;

    test('keeps nested folder segments', () {
      expect(
        safeIncomingRelativePath('Photos/2024/pic.jpg'),
        'Photos${sep}2024${sep}pic.jpg',
      );
    });

    test('drops traversal segments', () {
      expect(
        safeIncomingRelativePath('../evil/../../secret.txt'),
        'evil${sep}secret.txt',
      );
      expect(safeIncomingRelativePath('folder/..'), 'folder');
    });

    test('sanitizes every segment', () {
      expect(safeIncomingRelativePath('a:b/c?.txt'), 'a_b${sep}c_.txt');
      expect(safeIncomingRelativePath('CON/file.txt'), '_CON${sep}file.txt');
    });

    test('falls back to a safe file name when no segments remain', () {
      expect(safeIncomingRelativePath('..'), 'shared-file');
      expect(safeIncomingRelativePath(''), 'shared-file');
    });
  });
}
