import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Outcome of an automatic UPnP IGD router port-mapping attempt.
class UpnpMappingResult {
  /// Creates a [UpnpMappingResult].
  const UpnpMappingResult({
    required this.success,
    this.externalIp,
    this.externalPort,
    this.internalPort,
    this.controlUrl,
    this.serviceType,
    this.message,
  });

  final bool success;
  final String? externalIp;
  final int? externalPort;
  final int? internalPort;
  final Uri? controlUrl;
  final String? serviceType;
  final String? message;
}

/// Discovers an Internet Gateway Device (UPnP IGD) and opens a TCP/UDP port.
class UpnpMapper {
  static const String _ssdpMulticastIp = '239.255.255.250';
  static const int _ssdpPort = 1900;

  static const List<String> _searchTargets = <String>[
    'urn:schemas-upnp-org:device:InternetGatewayDevice:1',
    'urn:schemas-upnp-org:service:WANIPConnection:1',
    'urn:schemas-upnp-org:service:WANPPPConnection:1',
  ];

  /// Attempts to map [internalPort] -> [externalPort] on the local LAN router.
  Future<UpnpMappingResult> mapPort({
    required String localIp,
    required int internalPort,
    int? externalPort,
    String protocol = 'TCP',
    String description = 'AnyLAN',
    Duration timeout = const Duration(seconds: 2),
  }) async {
    final targetExternalPort = externalPort ?? internalPort;
    try {
      final location = await _discoverGatewayLocation(timeout: timeout);
      if (location == null) {
        return const UpnpMappingResult(
          success: false,
          message: 'No UPnP router discovered on this network.',
        );
      }

      final service = await _fetchWanService(location, timeout: timeout);
      if (service == null) {
        return const UpnpMappingResult(
          success: false,
          message: 'Router did not expose WANIPConnection/WANPPPConnection.',
        );
      }

      final mappedOk = await _addPortMapping(
        controlUrl: service.controlUrl,
        serviceType: service.serviceType,
        localIp: localIp,
        internalPort: internalPort,
        externalPort: targetExternalPort,
        protocol: protocol,
        description: description,
        timeout: timeout,
      );

      if (!mappedOk) {
        return UpnpMappingResult(
          success: false,
          controlUrl: service.controlUrl,
          serviceType: service.serviceType,
          message: 'Router rejected UPnP AddPortMapping.',
        );
      }

      final externalIp = await _getExternalIpAddress(
        controlUrl: service.controlUrl,
        serviceType: service.serviceType,
        timeout: timeout,
      );

      return UpnpMappingResult(
        success: true,
        externalIp: externalIp,
        externalPort: targetExternalPort,
        internalPort: internalPort,
        controlUrl: service.controlUrl,
        serviceType: service.serviceType,
        message: externalIp != null
            ? 'UPnP opened $externalIp:$targetExternalPort'
            : 'UPnP opened port $targetExternalPort',
      );
    } catch (e) {
      return UpnpMappingResult(
        success: false,
        message: 'UPnP probe failed: $e',
      );
    }
  }

  /// Removes a previously added UPnP port mapping (best-effort).
  Future<void> unmapPort({
    required Uri controlUrl,
    required String serviceType,
    required int externalPort,
    String protocol = 'TCP',
    Duration timeout = const Duration(seconds: 2),
  }) async {
    final body = '''<?xml version="1.0"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:DeletePortMapping xmlns:u="$serviceType">
      <NewRemoteHost></NewRemoteHost>
      <NewExternalPort>$externalPort</NewExternalPort>
      <NewProtocol>$protocol</NewProtocol>
    </u:DeletePortMapping>
  </s:Body>
</s:Envelope>''';

    await _sendSoapAction(
      controlUrl: controlUrl,
      serviceType: serviceType,
      action: 'DeletePortMapping',
      envelopeXml: body,
      timeout: timeout,
    );
  }

  Future<Uri?> _discoverGatewayLocation({required Duration timeout}) async {
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      final completer = Completer<Uri?>();

      final sub = socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = socket?.receive();
        if (dg == null) return;
        final response = utf8.decode(dg.data, allowMalformed: true);
        final match = RegExp(
          r'^LOCATION:\s*(.+)$',
          caseSensitive: false,
          multiLine: true,
        ).firstMatch(response);
        if (match != null) {
          final rawUrl = match.group(1)?.trim();
          final parsed = rawUrl != null ? Uri.tryParse(rawUrl) : null;
          if (parsed != null && !completer.isCompleted) {
            completer.complete(parsed);
          }
        }
      });

      final targetAddr = InternetAddress(_ssdpMulticastIp);
      for (final st in _searchTargets) {
        final msg = 'M-SEARCH * HTTP/1.1\r\n'
            'HOST: $_ssdpMulticastIp:$_ssdpPort\r\n'
            'MAN: "ssdp:discover"\r\n'
            'MX: 1\r\n'
            'ST: $st\r\n\r\n';
        socket.send(utf8.encode(msg), targetAddr, _ssdpPort);
      }

      try {
        return await completer.future.timeout(timeout, onTimeout: () => null);
      } finally {
        await sub.cancel();
      }
    } catch (_) {
      return null;
    } finally {
      socket?.close();
    }
  }

  Future<({Uri controlUrl, String serviceType})?> _fetchWanService(
    Uri location, {
    required Duration timeout,
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final req = await client.getUrl(location);
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != HttpStatus.ok) return null;
      final xml = await utf8.decodeStream(resp);
      return parseWanServiceFromXml(location, xml);
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Extracts a WANIPConnection/WANPPPConnection service control URL from XML.
  static ({Uri controlUrl, String serviceType})? parseWanServiceFromXml(
    Uri deviceLocation,
    String xml,
  ) {
    final serviceBlocks = RegExp(
      r'<service>([\s\S]*?)</service>',
      caseSensitive: false,
    ).allMatches(xml);

    for (final block in serviceBlocks) {
      final content = block.group(1) ?? '';
      final typeMatch = RegExp(
        r'<serviceType>\s*([^<]+)\s*</serviceType>',
        caseSensitive: false,
      ).firstMatch(content);
      final controlMatch = RegExp(
        r'<controlURL>\s*([^<]+)\s*</controlURL>',
        caseSensitive: false,
      ).firstMatch(content);

      if (typeMatch == null || controlMatch == null) continue;
      final serviceType = typeMatch.group(1)!.trim();
      final controlRaw = controlMatch.group(1)!.trim();
      if (serviceType.contains('WANIPConnection') ||
          serviceType.contains('WANPPPConnection')) {
        return (
          controlUrl: deviceLocation.resolve(controlRaw),
          serviceType: serviceType,
        );
      }
    }
    return null;
  }

  Future<bool> _addPortMapping({
    required Uri controlUrl,
    required String serviceType,
    required String localIp,
    required int internalPort,
    required int externalPort,
    required String protocol,
    required String description,
    required Duration timeout,
  }) async {
    final body = '''<?xml version="1.0"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:AddPortMapping xmlns:u="$serviceType">
      <NewRemoteHost></NewRemoteHost>
      <NewExternalPort>$externalPort</NewExternalPort>
      <NewProtocol>$protocol</NewProtocol>
      <NewInternalPort>$internalPort</NewInternalPort>
      <NewInternalClient>$localIp</NewInternalClient>
      <NewEnabled>1</NewEnabled>
      <NewPortMappingDescription>$description</NewPortMappingDescription>
      <NewLeaseDuration>3600</NewLeaseDuration>
    </u:AddPortMapping>
  </s:Body>
</s:Envelope>''';

    final resp = await _sendSoapAction(
      controlUrl: controlUrl,
      serviceType: serviceType,
      action: 'AddPortMapping',
      envelopeXml: body,
      timeout: timeout,
    );
    return resp != null && resp.statusCode == HttpStatus.ok;
  }

  Future<String?> _getExternalIpAddress({
    required Uri controlUrl,
    required String serviceType,
    required Duration timeout,
  }) async {
    final body = '''<?xml version="1.0"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:GetExternalIPAddress xmlns:u="$serviceType" />
  </s:Body>
</s:Envelope>''';

    final resp = await _sendSoapAction(
      controlUrl: controlUrl,
      serviceType: serviceType,
      action: 'GetExternalIPAddress',
      envelopeXml: body,
      timeout: timeout,
    );
    if (resp == null || resp.statusCode != HttpStatus.ok) return null;
    final match = RegExp(
      r'<NewExternalIPAddress>\s*([^<\s]+)\s*</NewExternalIPAddress>',
      caseSensitive: false,
    ).firstMatch(resp.body);
    return match?.group(1)?.trim();
  }

  Future<({int statusCode, String body})?> _sendSoapAction({
    required Uri controlUrl,
    required String serviceType,
    required String action,
    required String envelopeXml,
    required Duration timeout,
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final req = await client.postUrl(controlUrl);
      req.headers.set('Content-Type', 'text/xml; charset="utf-8"');
      req.headers.set('SOAPAction', '"$serviceType#$action"');
      req.write(envelopeXml);
      final resp = await req.close().timeout(timeout);
      final body = await utf8.decodeStream(resp);
      return (statusCode: resp.statusCode, body: body);
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }
}
