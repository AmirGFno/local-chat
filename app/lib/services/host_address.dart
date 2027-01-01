/// Reads, checks and corrects the server address the user types or has saved.
///
/// The chat server answers on port 8080 (`server/index.js`, `LocalHost.defaultPort`).
/// A saved address with a stale port or a stale LAN IP is the usual reason for
/// "connection refused", so every check lives here, in pure Dart, and the
/// screens and the controller share it (and the unit test covers it).
library;

/// Default port of the chat server.
const int kServerPort = 8080;

/// A parsed chat address: `ws://host:port`.
class HostUrl {
  const HostUrl({
    required this.scheme,
    required this.host,
    required this.port,
    required this.explicitPort,
  });

  /// 'ws' or 'wss'.
  final String scheme;

  /// Host name or IP, without brackets for IPv6.
  final String host;

  /// The port, defaulting to [kServerPort] when the address has none.
  final int port;

  /// True when the user wrote the port (`host:8080`).
  final bool explicitPort;

  bool get isSecure => scheme == 'wss';

  /// Loopback addresses belong to this device.
  bool get isLoopback =>
      host == '127.0.0.1' || host.toLowerCase() == 'localhost' || host == '::1';

  /// Whether this looks like an address on the local network (and not loopback).
  bool get isLanIp {
    if (!_ipv4.hasMatch(host) || isLoopback) return false;
    return host.startsWith('10.') ||
        host.startsWith('192.168.') ||
        RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(host);
  }

  /// The same address with another port.
  HostUrl withPort(int newPort) =>
      HostUrl(scheme: scheme, host: host, port: newPort, explicitPort: true);

  /// The same address with another host, keeping the port.
  HostUrl withHost(String newHost) =>
      HostUrl(scheme: scheme, host: newHost, port: port, explicitPort: explicitPort);

  @override
  String toString() {
    final h = host.contains(':') ? '[$host]' : host;
    return '$scheme://$h:$port';
  }

  static final RegExp _ipv4 = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$');
}

/// What is wrong (or worth a nudge) about an address.
enum HostIssue {
  /// Nothing typed.
  empty,

  /// The host part cannot be read at all.
  badFormat,

  /// The port is missing/outside 1..65535.
  badPort,

  /// No `ws://` in front: it is added automatically, but say so.
  missingScheme,

  /// A port other than the server's 8080 (a very common reason for refusal).
  notDefaultPort,

  /// The address points at the local network, but at a different IP than this
  /// device's current one: the host machine probably moved.
  staleIp,
}

/// Severity of an [HostIssue].
enum HostSeverity {
  /// Fine: nothing to show.
  ok,

  /// A hint; connecting is still allowed.
  advisory,

  /// Must be corrected before connecting.
  blocking,
}

/// Result of [HostAddress.check].
class HostCheck {
  const HostCheck({
    required this.raw,
    required this.normalized,
    this.url,
    this.issue = HostIssue.empty,
    this.severity = HostSeverity.ok,
    this.suggestion,
    this.currentIp,
  });

  /// What the user typed (trimmed by the caller or not, both fine).
  final String raw;

  /// The address to connect to (scheme and default port filled in).
  final String normalized;

  /// Parsed address, when it could be read.
  final HostUrl? url;

  final HostIssue issue;
  final HostSeverity severity;

  /// Address to offer instead (platform default, port 8080, current IP).
  final String? suggestion;

  /// This device's current LAN IP, when the issue is [HostIssue.staleIp].
  final String? currentIp;

  bool get ok => severity == HostSeverity.ok;
  bool get isBlocking => severity == HostSeverity.blocking;
  bool get isAdvisory => severity == HostSeverity.advisory;

  /// The connectable address, or null when the address cannot be used.
  String? get target => isBlocking ? null : normalized;
}

/// Checks against the server address rules. Pure functions only.
class HostAddress {
  HostAddress._();

  static const int defaultPort = kServerPort;

  /// The address "Reset to default" goes back to: this device's *current* LAN
  /// address (`ws://<ip>:8080`), which is also the address the hosting device
  /// shows to other devices. Without a LAN address (offline, no Wi-Fi) the
  /// loopback address is used, on every platform: it still reaches a host that
  /// runs on this device, and it never points at a made-up IP.
  static String platformDefault(String? lanIp) {
    final ip = lanIp?.trim() ?? '';
    return 'ws://${ip.isEmpty ? '127.0.0.1' : ip}:$defaultPort';
  }

  /// Adds the scheme when it is missing and maps http(s) to ws(s), so that
  /// `192.168.1.103:8080`, `http://x:8080` and `ws://x:8080` all work.
  static String normalize(String raw) {
    final value = raw.trim().replaceAll(RegExp(r'\s+'), '');
    if (value.isEmpty) return value;
    final lower = value.toLowerCase();
    if (lower.startsWith('ws://') || lower.startsWith('wss://')) return value;
    if (lower.startsWith('ws:') || lower.startsWith('wss:')) {
      return 'ws://${value.substring(value.indexOf(':') + 1).replaceFirst(RegExp(r'^/+'), '')}';
    }
    if (lower.startsWith('http://')) return 'ws://${value.substring(7)}';
    if (lower.startsWith('https://')) return 'wss://${value.substring(8)}';
    return 'ws://$value';
  }

  /// True when the text starts with a web-socket scheme.
  static bool hasScheme(String raw) {
    final lower = raw.trim().toLowerCase();
    return lower.startsWith('ws://') || lower.startsWith('wss://');
  }

  /// Parses `[ws[s]://]host[:port]`. Returns null when the host cannot be read.
  static HostUrl? parse(String raw) {
    final text = normalize(raw);
    if (text.isEmpty) return null;
    final match = _pattern.firstMatch(text);
    if (match == null) return null;
    final scheme = (match.group(1) ?? 'ws').toLowerCase();
    var host = match.group(2) ?? '';
    if (host.startsWith('[') && host.endsWith(']')) {
      host = host.substring(1, host.length - 1);
    }
    if (host.isEmpty) return null;
    final portText = match.group(3);
    if (portText == null) {
      return HostUrl(
        scheme: scheme,
        host: host,
        port: defaultPort,
        explicitPort: false,
      );
    }
    final port = int.tryParse(portText);
    if (port == null) return null;
    return HostUrl(scheme: scheme, host: host, port: port, explicitPort: true);
  }

  static final RegExp _pattern = RegExp(
    r'^(?:(ws|wss)://)?(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9._\-]+)(?::(\d{1,6}))?/*$',
  );

  /// Full check used by the settings screen and before every connect.
  ///
  /// [lanIp] is this device's current LAN address (null when unknown); the
  /// suggestion is always an address built from it (see [platformDefault]).
  static HostCheck check(String raw, {String? lanIp}) {
    final trimmed = raw.trim();
    final fallback = platformDefault(lanIp);
    if (trimmed.isEmpty) {
      return HostCheck(
        raw: trimmed,
        normalized: '',
        issue: HostIssue.empty,
        severity: HostSeverity.blocking,
        suggestion: fallback,
      );
    }

    final url = parse(trimmed);
    if (url == null) {
      return HostCheck(
        raw: trimmed,
        normalized: normalize(trimmed),
        issue: HostIssue.badFormat,
        severity: HostSeverity.blocking,
        suggestion: fallback,
      );
    }

    final normalized = url.toString();

    // The port must be a real one; anything else cannot be dialled at all.
    if (url.port < 1 || url.port > 65535) {
      return HostCheck(
        raw: trimmed,
        normalized: normalized,
        url: url,
        issue: HostIssue.badPort,
        severity: HostSeverity.blocking,
        suggestion: url.withPort(defaultPort).toString(),
      );
    }

    // A stale LAN IP: this device sits on another address than the saved one.
    final currentIp = lanIp?.trim();
    if (url.isLanIp && currentIp != null && currentIp.isNotEmpty && url.host != currentIp) {
      return HostCheck(
        raw: trimmed,
        normalized: normalized,
        url: url,
        issue: HostIssue.staleIp,
        severity: HostSeverity.advisory,
        // Keep the port the user chose, unless it is not the server's 8080.
        suggestion: (url.port == defaultPort ? url.withHost(currentIp) : url.withHost(currentIp).withPort(defaultPort))
            .toString(),
        currentIp: currentIp,
      );
    }

    // The server's port is 8080: anything else is usually the reason a
    // connection is refused. It still connects, but the hint is shown.
    if (url.port != defaultPort && !url.isSecure) {
      return HostCheck(
        raw: trimmed,
        normalized: normalized,
        url: url,
        issue: HostIssue.notDefaultPort,
        severity: HostSeverity.advisory,
        suggestion: url.withPort(defaultPort).toString(),
      );
    }

    if (!hasScheme(trimmed)) {
      return HostCheck(
        raw: trimmed,
        normalized: normalized,
        url: url,
        issue: HostIssue.missingScheme,
        severity: HostSeverity.advisory,
        suggestion: normalized,
      );
    }

    return HostCheck(
      raw: trimmed,
      normalized: normalized,
      url: url,
      severity: HostSeverity.ok,
    );
  }
}
