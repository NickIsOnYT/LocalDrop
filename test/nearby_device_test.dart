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

  group('parseServerAddressInput', () {
    test('accepts a bare IP address or hostname', () {
      final ip = parseServerAddressInput('192.168.1.10');
      expect(ip?.host, '192.168.1.10');
      expect(ip?.port, isNull);
      expect(ip?.useTls, isFalse);

      final host = parseServerAddressInput('nickpc-w11');
      expect(host?.host, 'nickpc-w11');
      expect(host?.port, isNull);
    });

    test('accepts host:port and IPv6 literals', () {
      final hostPort = parseServerAddressInput('192.168.1.10:45823');
      expect(hostPort?.host, '192.168.1.10');
      expect(hostPort?.port, 45823);

      final ipv6 = parseServerAddressInput('::1');
      expect(ipv6?.host, '::1');
      expect(ipv6?.port, isNull);

      final bracketed = parseServerAddressInput('[::1]:45823');
      expect(bracketed?.host, '::1');
      expect(bracketed?.port, 45823);
    });

    test('accepts full URLs and extracts the TLS flag', () {
      final plain = parseServerAddressInput('http://192.168.1.10:45823');
      expect(plain?.host, '192.168.1.10');
      expect(plain?.port, 45823);
      expect(plain?.useTls, isFalse);

      final tls = parseServerAddressInput('https://drop.example.com:8443/');
      expect(tls?.host, 'drop.example.com');
      expect(tls?.port, 8443);
      expect(tls?.useTls, isTrue);
    });

    test('rejects empty, credentialed, and path-bearing input', () {
      expect(parseServerAddressInput(''), isNull);
      expect(parseServerAddressInput('   '), isNull);
      expect(
        parseServerAddressInput('http://user:pass@192.168.1.10:45823'),
        isNull,
      );
      expect(parseServerAddressInput('http://192.168.1.10:45823/api'), isNull);
      expect(parseServerAddressInput('192.168.1.10:45823/extra'), isNull);
      expect(parseServerAddressInput('bad host'), isNull);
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
