// Reads, checks and repairs the server address. Covers the wrong-port and
// old-IP cases behind "connection refused", plus the platform defaults.
import 'package:flutter_test/flutter_test.dart';
import 'package:local_chat/services/host_address.dart';

void main() {
  group('normalize', () {
    test('adds ws:// when the scheme is missing', () {
      expect(HostAddress.normalize('192.168.1.103:8080'), 'ws://192.168.1.103:8080');
      expect(HostAddress.normalize('  host:8080  '), 'ws://host:8080');
      expect(HostAddress.normalize('127.0.0.1:8080'), 'ws://127.0.0.1:8080');
    });

    test('keeps ws:// and wss:// as they are', () {
      expect(HostAddress.normalize('ws://192.168.1.5:8080'), 'ws://192.168.1.5:8080');
      expect(HostAddress.normalize('wss://chat.example.com'), 'wss://chat.example.com');
    });

    test('maps http(s) to ws(s)', () {
      expect(HostAddress.normalize('http://192.168.1.5:8080'), 'ws://192.168.1.5:8080');
      expect(HostAddress.normalize('https://chat.example.com'), 'wss://chat.example.com');
    });

    test('an empty address stays empty', () {
      expect(HostAddress.normalize(''), '');
      expect(HostAddress.normalize('   '), '');
    });
  });

  group('parse', () {
    test('reads host, port and whether the port was written', () {
      final url = HostAddress.parse('ws://192.168.1.5:7652')!;
      expect(url.host, '192.168.1.5');
      expect(url.port, 7652);
      expect(url.explicitPort, isTrue);
      expect(url.toString(), 'ws://192.168.1.5:7652');
    });

    test('a missing port means the server default', () {
      final url = HostAddress.parse('ws://192.168.1.5')!;
      expect(url.port, HostAddress.defaultPort);
      expect(url.explicitPort, isFalse);
      expect(url.toString(), 'ws://192.168.1.5:8080');
    });

    test('an unreadable host gives null', () {
      expect(HostAddress.parse('ws://'), isNull);
      expect(HostAddress.parse('ws://host:abc'), isNull);
      expect(HostAddress.parse(''), isNull);
      // Spaces are dropped before parsing.
      expect(HostAddress.parse('ws://a b c')!.host, 'abc');
    });

    test('IPv6 keeps its brackets in the address', () {
      final url = HostAddress.parse('[::1]:8080')!;
      expect(url.host, '::1');
      expect(url.port, 8080);
      expect(url.toString(), 'ws://[::1]:8080');
      expect(url.isLoopback, isTrue);
    });
  });

  group('platform default', () {
    test('Windows uses loopback, Android the current LAN address', () {
      expect(HostAddress.platformDefault('192.168.1.23', isWindows: true), 'ws://127.0.0.1:8080');
      expect(HostAddress.platformDefault('192.168.1.23', isWindows: false), 'ws://192.168.1.23:8080');
    });

    test('without an IP the documented sample address is used', () {
      expect(HostAddress.platformDefault(null, isWindows: false), 'ws://192.168.1.104:8080');
      expect(HostAddress.platformDefault('  ', isWindows: false), 'ws://192.168.1.104:8080');
    });
  });

  group('check', () {
    test('a correct address is fine (severity ok)', () {
      final check = HostAddress.check('ws://192.168.1.5:8080', lanIp: '192.168.1.5', isWindows: false);
      expect(check.severity, HostSeverity.ok);
      expect(check.url!.port, 8080);
      expect(check.target, 'ws://192.168.1.5:8080');
    });

    test('an empty address blocks with the platform default', () {
      final check = HostAddress.check('', lanIp: '192.168.1.5', isWindows: true);
      expect(check.issue, HostIssue.empty);
      expect(check.isBlocking, isTrue);
      expect(check.target, isNull);
      expect(check.suggestion, 'ws://127.0.0.1:8080');
    });

    test('the wrong port from the report is a hint with the fix', () {
      // ws://192.168.1.103:7652 refused the connection; 8080 is right.
      final check = HostAddress.check('ws://192.168.1.103:7652', lanIp: '192.168.1.103', isWindows: false);
      expect(check.issue, HostIssue.notDefaultPort);
      expect(check.isAdvisory, isTrue);
      expect(check.url!.port, 7652);
      expect(check.suggestion, 'ws://192.168.1.103:8080');
      // A hint still connects (the user may run the host on another port).
      expect(check.target, 'ws://192.168.1.103:7652');
    });

    test('a port outside 1..65535 blocks', () {
      for (final bad in ['ws://192.168.1.5:0', 'ws://192.168.1.5:65536', 'ws://192.168.1.5:999999']) {
        final check = HostAddress.check(bad, lanIp: '192.168.1.5', isWindows: false);
        expect(check.issue, HostIssue.badPort, reason: bad);
        expect(check.isBlocking, isTrue, reason: bad);
        expect(check.target, isNull, reason: bad);
        expect(check.suggestion, 'ws://192.168.1.5:8080', reason: bad);
      }
      // 1 and 65535 themselves are valid ports.
      expect(HostAddress.check('ws://1.2.3.4:1', isWindows: false).isBlocking, isFalse);
      expect(HostAddress.check('ws://1.2.3.4:65535', isWindows: false).isBlocking, isFalse);
    });

    test('an old IP warns and offers this device IP', () {
      final check = HostAddress.check('ws://192.168.1.99:8080', lanIp: '192.168.1.103', isWindows: false);
      expect(check.issue, HostIssue.staleIp);
      expect(check.isAdvisory, isTrue);
      expect(check.currentIp, '192.168.1.103');
      expect(check.suggestion, 'ws://192.168.1.103:8080');
    });

    test('an old IP with a wrong port suggests both fixes at once', () {
      final check = HostAddress.check('ws://192.168.1.99:7652', lanIp: '192.168.1.103', isWindows: false);
      expect(check.issue, HostIssue.staleIp);
      expect(check.suggestion, 'ws://192.168.1.103:8080');
    });

    test('no warning when the current IP is unknown or is not a LAN IP', () {
      expect(
        HostAddress.check('ws://192.168.1.99:8080', isWindows: false).issue,
        isNot(HostIssue.staleIp),
      );
      expect(
        HostAddress.check('ws://chat.example.com:8080', lanIp: '192.168.1.103', isWindows: false).issue,
        isNot(HostIssue.staleIp),
      );
      // Loopback never "moved".
      expect(
        HostAddress.check('ws://127.0.0.1:8080', lanIp: '192.168.1.103', isWindows: true).severity,
        HostSeverity.ok,
      );
    });

    test('a missing ws:// is a hint and is added automatically', () {
      final check = HostAddress.check('192.168.1.5:8080', lanIp: '192.168.1.5', isWindows: false);
      expect(check.issue, HostIssue.missingScheme);
      expect(check.isAdvisory, isTrue);
      expect(check.normalized, 'ws://192.168.1.5:8080');
      expect(check.target, 'ws://192.168.1.5:8080');
    });

    test('http:// is read as a ws address', () {
      final check = HostAddress.check('http://192.168.1.5:8080', lanIp: '192.168.1.5', isWindows: false);
      expect(check.issue, HostIssue.missingScheme);
      expect(check.normalized, 'ws://192.168.1.5:8080');
    });

    test('an unreadable address blocks with the default', () {
      final check = HostAddress.check('ws://host:abc', lanIp: '192.168.1.5', isWindows: false);
      expect(check.issue, HostIssue.badFormat);
      expect(check.isBlocking, isTrue);
      expect(check.suggestion, 'ws://192.168.1.5:8080');
    });

    test('withHost and withPort keep the rest of the address', () {
      final url = HostAddress.parse('ws://192.168.1.99:8081')!;
      expect(url.withHost('10.0.0.7').toString(), 'ws://10.0.0.7:8081');
      expect(url.withPort(8080).toString(), 'ws://192.168.1.99:8080');
    });
  });
}
