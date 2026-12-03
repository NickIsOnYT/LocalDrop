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
}
