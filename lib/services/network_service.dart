import 'dart:convert';
import 'dart:io';

import 'package:network_info_plus/network_info_plus.dart';

/// Discovered local and optional external transport addresses for sharing.
class NetworkAddresses {
  /// Creates a [NetworkAddresses] snapshot.
  const NetworkAddresses({
    this.ipv4,
    this.ipv6,
    this.externalBaseUrl,
  });

  /// Primary LAN IPv4 address (e.g. `192.168.1.42`).
  final String? ipv4;

  /// Primary routable/ULA IPv6 address without zone ID.
  final String? ipv6;

  /// Optional external tunnel URL (e.g. Cloudflare Tunnel or Tailscale).
  final String? externalBaseUrl;
}

/// Resolves LAN IPv4, public/ULA IPv6, and formats shareable PocketNAS URLs.
class NetworkService {
  /// Creates a [NetworkService].
  NetworkService({NetworkInfo? networkInfo})
      : _networkInfo = networkInfo ?? NetworkInfo();

  final NetworkInfo _networkInfo;

  /// Detects available LAN IPv4 and IPv6 addresses.
  Future<NetworkAddresses> detectAddresses({String? externalBaseUrl}) async {
    String? wifiIpv4;
    String? wifiIpv6;

    try {
      wifiIpv4 = _cleanIpv4(await _networkInfo.getWifiIP());
    } catch (_) {
      // Desktop Ethernet or headless environments may not expose Wi-Fi info.
    }

    try {
      wifiIpv6 = _cleanIpv6(await _networkInfo.getWifiIPv6());
    } catch (_) {
      // Ignore plugin unavailability and fall back to NetworkInterface scan.
    }

    String? fallbackIpv4;
    String? fallbackIpv6;

    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.any,
        includeLoopback: false,
      );

      final ipv4Candidates = <String>[];
      final ipv6Candidates = <String>[];

      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (addr.isLoopback || addr.isLinkLocal) continue;
          if (addr.type == InternetAddressType.IPv4) {
            final clean = _cleanIpv4(addr.address);
            if (clean != null) ipv4Candidates.add(clean);
          } else if (addr.type == InternetAddressType.IPv6) {
            final clean = _cleanIpv6(addr.address);
            if (clean != null) ipv6Candidates.add(clean);
          }
        }
      }

      fallbackIpv4 = _pickPreferredIpv4(ipv4Candidates);
      fallbackIpv6 = _pickPreferredIpv6(ipv6Candidates);
    } catch (_) {
      // Keep plugin values if interface listing fails.
    }

    return NetworkAddresses(
      ipv4: wifiIpv4 ?? fallbackIpv4,
      ipv6: wifiIpv6 ?? fallbackIpv6,
      externalBaseUrl: _normalizeExternalBase(externalBaseUrl),
    );
  }

  /// Builds a shareable URL for guests.
  static String buildShareUrl({
    required String host,
    required int port,
    required String roomToken,
    bool isIpv6 = false,
    String? externalBaseUrl,
  }) {
    final normalizedExternal = _normalizeExternalBase(externalBaseUrl);
    final encodedToken = Uri.encodeQueryComponent(roomToken);

    if (normalizedExternal != null) {
      return '$normalizedExternal/?token=$encodedToken';
    }

    final cleanHost = isIpv6 ? '[${host.split('%').first}]' : host;
    return 'http://$cleanHost:$port/?token=$encodedToken';
  }

  /// Builds a local host-privileged URL enabling browser control in Host-Only mode.
  static String buildHostPlayerUrl({
    required int port,
    required String roomToken,
    required String hostSecret,
  }) {
    final encodedToken = Uri.encodeQueryComponent(roomToken);
    final encodedHost = Uri.encodeQueryComponent(hostSecret);
    return 'http://127.0.0.1:$port/?token=$encodedToken&host=$encodedHost';
  }

  /// Builds a share URL containing a primary endpoint and optional fallback routes.
  static String buildMultiRouteShareUrl({
    required String primaryBaseUrl,
    required String roomToken,
    List<String> alternateBaseUrls = const <String>[],
  }) {
    final normalizedPrimary = _normalizeExternalBase(primaryBaseUrl) ?? primaryBaseUrl;
    final params = <String>['token=${Uri.encodeQueryComponent(roomToken)}'];
    for (final alt in alternateBaseUrls) {
      final clean = _normalizeExternalBase(alt);
      if (clean != null && clean != normalizedPrimary) {
        params.add('alt=${Uri.encodeQueryComponent(clean)}');
      }
    }
    return '$normalizedPrimary/?${params.join('&')}';
  }

  /// Packs all discovered transport endpoints into a single `anylan://` invite token.
  static String buildInviteCode({
    required String roomToken,
    required int port,
    String? lanIpv4,
    String? ipv6,
    String? publicIpv4,
    int? publicPort,
    String? stunEndpoint,
    String? externalBaseUrl,
  }) {
    final payload = <String, dynamic>{
      't': roomToken,
      'l': 'http://${lanIpv4 ?? '127.0.0.1'}:$port',
    };
    if (ipv6 != null && ipv6.isNotEmpty) {
      payload['v'] = 'http://[${ipv6.split('%').first}]:$port';
    }
    if (publicIpv4 != null && publicIpv4.isNotEmpty) {
      payload['p'] = 'http://$publicIpv4:${publicPort ?? port}';
    }
    if (stunEndpoint != null && stunEndpoint.isNotEmpty) {
      payload['s'] = stunEndpoint;
    }
    final normalizedExternal = _normalizeExternalBase(externalBaseUrl);
    if (normalizedExternal != null) {
      payload['e'] = normalizedExternal;
    }
    final encoded =
        base64UrlEncode(utf8.encode(jsonEncode(payload))).replaceAll('=', '');
    return 'anylan://$encoded';
  }

  static String? _cleanIpv4(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty ||
        trimmed == '0.0.0.0' ||
        trimmed.startsWith('127.') ||
        trimmed.startsWith('169.254.')) {
      return null;
    }
    return trimmed;
  }

  static String? _cleanIpv6(String? raw) {
    if (raw == null) return null;
    final withoutZone = raw.trim().split('%').first.toLowerCase();
    if (withoutZone.isEmpty ||
        withoutZone == '::' ||
        withoutZone == '::1' ||
        withoutZone.startsWith('fe80:')) {
      return null;
    }
    return withoutZone;
  }

  static String? _pickPreferredIpv4(List<String> candidates) {
    if (candidates.isEmpty) return null;
    for (final ip in candidates) {
      if (ip.startsWith('192.168.') || ip.startsWith('10.')) {
        return ip;
      }
    }
    for (final ip in candidates) {
      if (ip.startsWith('172.')) {
        return ip;
      }
    }
    return candidates.first;
  }

  static String? _pickPreferredIpv6(List<String> candidates) {
    if (candidates.isEmpty) return null;
    // Prefer global unicast (`2000::/3` -> starts with `2` or `3`) over ULA.
    for (final ip in candidates) {
      if (ip.startsWith('2') || ip.startsWith('3')) {
        return ip;
      }
    }
    return candidates.first;
  }

  static String? _normalizeExternalBase(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    return trimmed.endsWith('/')
        ? trimmed.substring(0, trimmed.length - 1)
        : trimmed;
  }
}
