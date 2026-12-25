import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../core/extension_registry.dart';
import '../core/udp_tunnel.dart';
import '../models/file_item.dart';

/// Parsed components of an AnyLAN guest share invite or link.
class ParsedShareLink {
  /// Creates a [ParsedShareLink].
  const ParsedShareLink({
    required this.baseUri,
    required this.roomToken,
    this.routeLabel = 'Direct',
    this.isUdpTunnel = false,
  });

  /// Base server URI without query parameters or trailing slash.
  final Uri baseUri;

  /// Room access token extracted from `?token=...` (may be empty).
  final String roomToken;

  /// Human-readable label for this route candidate (`LAN`, `Public`, `STUN UDP`).
  final String routeLabel;

  /// Whether this candidate connects over [UdpTunnelClient] rather than direct TCP.
  final bool isUdpTunnel;

  /// Parses a user-pasted share URL (e.g. `http://192.168.1.2:8080/?token=...`).
  ///
  /// Throws a [FormatException] when the input cannot be parsed into a valid
  /// HTTP/HTTPS host URI.
  static ParsedShareLink parse(String rawInput, {String? overrideToken}) {
    return parseCandidates(rawInput, overrideToken: overrideToken).first;
  }

  /// Parses an `anylan://` invite token or URL (`http://...` + optional `?alt=`)
  /// into route candidates ordered LAN-first (shortest route).
  static List<ParsedShareLink> parseCandidates(
    String rawInput, {
    String? overrideToken,
  }) {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('Paste an AnyLAN invite or link first.');
    }

    if (trimmed.toLowerCase().startsWith('anylan://')) {
      return _parseInviteCode(trimmed, overrideToken: overrideToken);
    }

    final withScheme =
        trimmed.contains('://') ? trimmed : 'http://$trimmed';
    final uri = Uri.tryParse(withScheme);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      throw const FormatException(
        'Enter a valid AnyLAN invite (anylan://...) or URL.',
      );
    }

    final queryToken = uri.queryParameters['token']?.trim() ?? '';
    final override = overrideToken?.trim() ?? '';
    final resolvedToken = override.isNotEmpty ? override : queryToken;

    final primary = ParsedShareLink(
      baseUri: _stripQueryAndPath(uri),
      roomToken: resolvedToken,
      routeLabel: _classifyRouteLabel(uri.host),
    );

    final candidates = <ParsedShareLink>[primary];
    final alts = uri.queryParametersAll['alt'] ?? const <String>[];
    for (final rawAlt in alts) {
      _tryAddCandidate(candidates, rawAlt, resolvedToken);
    }

    // Prefer private LAN routes before public/tunnel routes (shortest route).
    candidates.sort((a, b) => _routePriority(a).compareTo(_routePriority(b)));
    return candidates;
  }

  static List<ParsedShareLink> _parseInviteCode(
    String rawInput, {
    String? overrideToken,
  }) {
    final encoded = rawInput.substring('anylan://'.length).trim();
    if (encoded.isEmpty) {
      throw const FormatException('Empty AnyLAN invite code.');
    }

    Map<String, dynamic> payload;
    try {
      final jsonText = utf8.decode(
        base64Url.decode(base64Url.normalize(encoded)),
      );
      final decoded = jsonDecode(jsonText);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid AnyLAN invite payload.');
      }
      payload = decoded;
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('Invalid or corrupted AnyLAN invite code.');
    }

    final override = overrideToken?.trim() ?? '';
    final token = override.isNotEmpty
        ? override
        : (payload['t'] as String? ?? '').trim();

    final candidates = <ParsedShareLink>[];
    for (final key in const <String>['l', 'v', 'p', 'e']) {
      final rawUrl = payload[key];
      if (rawUrl is String && rawUrl.trim().isNotEmpty) {
        _tryAddCandidate(candidates, rawUrl, token);
      }
    }

    final rawStun = payload['s'];
    if (rawStun is String && rawStun.trim().isNotEmpty) {
      _tryAddUdpCandidate(candidates, rawStun.trim(), token);
    }

    if (candidates.isEmpty) {
      throw const FormatException('Invite code contains no reachable addresses.');
    }

    candidates.sort((a, b) => _routePriority(a).compareTo(_routePriority(b)));
    return candidates;
  }

  static void _tryAddUdpCandidate(
    List<ParsedShareLink> candidates,
    String rawEndpoint,
    String token,
  ) {
    final sep = rawEndpoint.lastIndexOf(':');
    if (sep <= 0 || sep >= rawEndpoint.length - 1) return;
    final host = rawEndpoint.substring(0, sep).trim();
    final port = int.tryParse(rawEndpoint.substring(sep + 1).trim());
    if (host.isEmpty || port == null || port <= 0 || port > 65535) return;
    candidates.add(
      ParsedShareLink(
        baseUri: Uri(scheme: 'udp', host: host, port: port),
        roomToken: token,
        routeLabel: 'UDP Punch (STUN)',
        isUdpTunnel: true,
      ),
    );
  }

  static void _tryAddCandidate(
    List<ParsedShareLink> candidates,
    String rawUrl,
    String token,
  ) {
    final candidateUri = Uri.tryParse(
      rawUrl.contains('://') ? rawUrl.trim() : 'http://${rawUrl.trim()}',
    );
    if (candidateUri == null ||
        (candidateUri.scheme != 'http' && candidateUri.scheme != 'https') ||
        candidateUri.host.isEmpty) {
      return;
    }
    final cleaned = _stripQueryAndPath(candidateUri);
    if (candidates.any((c) => c.baseUri == cleaned)) return;
    candidates.add(
      ParsedShareLink(
        baseUri: cleaned,
        roomToken: token,
        routeLabel: _classifyRouteLabel(candidateUri.host),
      ),
    );
  }

  static Uri _stripQueryAndPath(Uri uri) {
    final cleanedPath = _normalizeBasePath(uri.path);
    return Uri(
      scheme: uri.scheme,
      userInfo: uri.userInfo,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: cleanedPath,
    );
  }

  static String _classifyRouteLabel(String host) {
    if (_isPrivateHost(host)) return 'LAN Direct';
    if (host.contains(':')) return 'IPv6 Direct';
    return 'Public / Tunnel';
  }

  static int _routePriority(ParsedShareLink link) {
    if (link.isUdpTunnel) return 3;
    if (_isPrivateHost(link.baseUri.host)) return 0;
    if (link.baseUri.host.contains(':')) return 1;
    return 2;
  }

  static bool _isPrivateHost(String host) {
    return host == 'localhost' ||
        host.startsWith('127.') ||
        host.startsWith('192.168.') ||
        host.startsWith('10.') ||
        RegExp(r'^172\.(1[6-9]|2\d|3[0-1])\.').hasMatch(host);
  }

  static String _normalizeBasePath(String rawPath) {
    if (rawPath.isEmpty || rawPath == '/' || rawPath == '/index.html') {
      return '';
    }
    var path = rawPath;
    if (path.endsWith('/index.html')) {
      path = path.substring(0, path.length - '/index.html'.length);
    }
    while (path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    return path;
  }
}

/// Authentication state returned by `GET /api/auth/status`.
class RoomAuthStatus {
  /// Creates a [RoomAuthStatus].
  const RoomAuthStatus({
    required this.tokenValid,
    required this.isProtected,
    required this.authenticated,
  });

  factory RoomAuthStatus.fromJson(Map<String, dynamic> json) {
    return RoomAuthStatus(
      tokenValid: json['tokenValid'] as bool? ?? false,
      isProtected: json['protected'] as bool? ?? false,
      authenticated: json['authenticated'] as bool? ?? false,
    );
  }

  /// Whether the room token matches the host's active token.
  final bool tokenValid;

  /// Whether the host enabled a room PIN/password.
  final bool isProtected;

  /// Whether this client session is authorized to access files.
  final bool authenticated;
}

/// Exception thrown by [NasClient] for network, auth, or API errors.
class NasClientException implements Exception {
  /// Creates a [NasClientException].
  const NasClientException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

/// Capabilities & active extensions reported by `GET /api/extensions`.
class RemoteNodeCapabilities {
  /// Creates a [RemoteNodeCapabilities].
  const RemoteNodeCapabilities({
    required this.extensions,
    required this.bridges,
  });

  factory RemoteNodeCapabilities.fromJson(Map<String, dynamic> json) {
    final rawExts = json['extensions'];
    final extMap = <String, bool>{};
    if (rawExts is Map<String, dynamic>) {
      for (final entry in rawExts.entries) {
        extMap[entry.key] = entry.value == true;
      }
    }
    final rawBridges = json['bridges'];
    final bridges = <PortBridgeRule>[];
    if (rawBridges is List<dynamic>) {
      for (final item in rawBridges.whereType<Map<String, dynamic>>()) {
        bridges.add(PortBridgeRule.fromJson(item));
      }
    }
    return RemoteNodeCapabilities(extensions: extMap, bridges: bridges);
  }

  final Map<String, bool> extensions;
  final List<PortBridgeRule> bridges;

  bool isEnabled(PocketExtensionId id) => extensions[id.wireId] ?? false;
}

/// Active local loopback tunnel (`127.0.0.1:<localPort>`) forwarding to a Host bridge.
class LocalLoopbackBridge {
  LocalLoopbackBridge._(
    this.rule,
    this._server,
    this._remoteBaseUri,
    this._roomToken,
    this._authToken,
  );

  final PortBridgeRule rule;
  final HttpServer _server;
  final Uri _remoteBaseUri;
  final String _roomToken;
  final String? _authToken;
  final HttpClient _client = HttpClient()..connectionTimeout = const Duration(seconds: 6);

  /// Local loopback port listening on `127.0.0.1`.
  int get localPort => _server.port;

  /// Local URL users/apps can open as if the service were running locally.
  String get localUrl => 'http://127.0.0.1:$localPort';

  static Future<LocalLoopbackBridge> start({
    required PortBridgeRule rule,
    required Uri remoteBaseUri,
    required String roomToken,
    String? authToken,
    int bindPort = 0,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, bindPort);
    final bridge = LocalLoopbackBridge._(
      rule,
      server,
      remoteBaseUri,
      roomToken,
      authToken,
    );
    bridge._serve();
    return bridge;
  }

  void _serve() {
    _server.listen((HttpRequest req) async {
      try {
        final rawPath = req.uri.path;
        final suffix = rawPath == '/' ? '' : rawPath;
        final basePath = _remoteBaseUri.path;
        final targetPath = '$basePath/ext/bridge/${rule.id}$suffix';

        final query = Map<String, String>.from(req.uri.queryParameters);
        final authToken = _authToken;
        if (_roomToken.isNotEmpty) query['token'] = _roomToken;
        if (authToken != null && authToken.isNotEmpty) {
          query['auth'] = authToken;
        }

        final targetUri = _remoteBaseUri.replace(
          path: targetPath,
          queryParameters: query.isEmpty ? null : query,
        );

        final upstreamReq = await _client.openUrl(req.method, targetUri);
        upstreamReq.followRedirects = false;
        req.headers.forEach((name, values) {
          final lower = name.toLowerCase();
          if (lower == 'host' || lower == 'connection') return;
          for (final v in values) {
            upstreamReq.headers.add(name, v);
          }
        });
        if (_roomToken.isNotEmpty) {
          upstreamReq.headers.set('x-room-token', _roomToken);
        }
        if (authToken != null && authToken.isNotEmpty) {
          upstreamReq.headers.set('authorization', 'Bearer $authToken');
        }

        if (req.method != 'GET' && req.method != 'HEAD') {
          await upstreamReq.addStream(req);
        }
        final upstreamResp = await upstreamReq.close();

        req.response.statusCode = upstreamResp.statusCode;
        upstreamResp.headers.forEach((name, values) {
          final lower = name.toLowerCase();
          if (lower == 'transfer-encoding' || lower == 'connection') return;
          for (final v in values) {
            req.response.headers.add(name, v);
          }
        });
        await upstreamResp.pipe(req.response);
      } catch (e) {
        req.response.statusCode = HttpStatus.badGateway;
        req.response.write('AnyLAN bridge error: $e');
        await req.response.close();
      }
    });
  }

  Future<void> close() async {
    _client.close(force: true);
    await _server.close(force: true);
  }
}

/// Progress callback `(bytesReceived, totalBytesOrNull)` for file downloads.
typedef DownloadProgressCallback = void Function(int received, int? total);

/// HTTP client communicating with a remote [NasServer] instance.
class NasClient {
  /// Creates a [NasClient].
  NasClient({HttpClient? httpClient})
      : _httpClient = httpClient ??
            (HttpClient()..connectionTimeout = const Duration(seconds: 3));

  final HttpClient _httpClient;

  ParsedShareLink? _activeLink;
  String? _authToken;
  UdpTunnelClient? _udpTunnel;

  /// Currently connected share link, or `null` when disconnected.
  ParsedShareLink? get activeLink => _activeLink;

  /// Whether the client currently holds a room link.
  bool get isConnected => _activeLink != null;

  /// Session auth token issued by `/api/auth/login` when room is protected.
  String? get authToken => _authToken;

  /// Connects to [link] and queries `/api/auth/status`.
  Future<RoomAuthStatus> connect(ParsedShareLink link) async {
    await _closeUdpTunnel();
    _authToken = null;

    if (link.isUdpTunnel) {
      UdpTunnelClient? tunnel;
      try {
        tunnel = await UdpTunnelClient.connect(
          host: link.baseUri.host,
          port: link.baseUri.port,
          roomToken: link.roomToken,
        );
        _udpTunnel = tunnel;
        _activeLink = ParsedShareLink(
          baseUri: tunnel.localBaseUri,
          roomToken: link.roomToken,
          routeLabel:
              'UDP Punch (${link.baseUri.host}:${link.baseUri.port})',
        );
        return await checkAuthStatus();
      } on NasClientException {
        await _closeUdpTunnel();
        _activeLink = null;
        _authToken = null;
        rethrow;
      } catch (e) {
        await _closeUdpTunnel();
        _activeLink = null;
        _authToken = null;
        throw NasClientException('UDP tunnel failed: $e');
      }
    }

    _activeLink = link;
    try {
      return await checkAuthStatus();
    } catch (_) {
      _activeLink = null;
      _authToken = null;
      rethrow;
    }
  }

  Future<void> _closeUdpTunnel() async {
    final tunnel = _udpTunnel;
    _udpTunnel = null;
    if (tunnel != null) {
      await tunnel.close();
    }
  }

  /// Tries [candidates] in shortest-route order (LAN first, then IPv6/Public).
  Future<RoomAuthStatus> connectShortestRoute(
    List<ParsedShareLink> candidates,
  ) async {
    if (candidates.isEmpty) {
      throw const NasClientException('No connection candidates provided.');
    }
    NasClientException? lastError;
    for (final candidate in candidates) {
      try {
        return await connect(candidate);
      } on NasClientException catch (e) {
        lastError = e;
      }
    }
    throw lastError ?? const NasClientException('Unable to reach host.');
  }

  /// Fetches enabled extensions and local port-bridge rules from the Host.
  Future<RemoteNodeCapabilities> fetchExtensions() async {
    final uri = _buildApiUri('/api/extensions');
    final payload = await _getJson(uri);
    if (payload is! Map<String, dynamic>) {
      throw const NasClientException('Unexpected extensions response.');
    }
    return RemoteNodeCapabilities.fromJson(payload);
  }

  /// Opens a local loopback proxy (`127.0.0.1`) pointing to a bridged Host port.
  Future<LocalLoopbackBridge> openLoopbackBridge(
    PortBridgeRule rule, {
    int bindPort = 0,
  }) {
    final link = _requireLink();
    return LocalLoopbackBridge.start(
      rule: rule,
      remoteBaseUri: link.baseUri,
      roomToken: link.roomToken,
      authToken: _authToken,
      bindPort: bindPort,
    );
  }

  /// Queries `GET /api/auth/status` for the active link.
  Future<RoomAuthStatus> checkAuthStatus() async {
    final uri = _buildApiUri('/api/auth/status');
    final payload = await _getJson(uri);
    if (payload is! Map<String, dynamic>) {
      throw const NasClientException('Unexpected auth status response.');
    }
    return RoomAuthStatus.fromJson(payload);
  }

  /// Authenticates against a password-protected room via `POST /api/auth/login`.
  Future<void> login(String password) async {
    final link = _requireLink();
    final uri = _buildApiUri('/api/auth/login');

    try {
      final request = await _httpClient.postUrl(uri);
      _applyAuthHeaders(request, link);
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(<String, String>{'password': password}));

      final response = await request.close();
      final body = await utf8.decodeStream(response);
      final decoded = _tryDecodeJson(body);

      if (response.statusCode != HttpStatus.ok) {
        final errorMsg = (decoded is Map<String, dynamic>)
            ? (decoded['error'] as String? ?? 'Authentication failed')
            : 'Authentication failed (HTTP ${response.statusCode})';
        throw NasClientException(errorMsg, statusCode: response.statusCode);
      }

      if (decoded is Map<String, dynamic>) {
        final token = decoded['authToken'] as String?;
        if (token != null && token.isNotEmpty) {
          _authToken = token;
        }
      }
    } on NasClientException {
      rethrow;
    } on SocketException catch (e) {
      throw NasClientException('Cannot reach host: ${e.message}');
    } on HttpException catch (e) {
      throw NasClientException('HTTP error: ${e.message}');
    }
  }

  /// Lists directory entries at [path] via `GET /api/files`.
  Future<List<FileItem>> listFiles({String path = ''}) async {
    final uri = _buildApiUri(
      '/api/files',
      extraQuery: path.isEmpty ? null : <String, String>{'path': path},
    );
    final payload = await _getJson(uri);
    if (payload is! List<dynamic>) {
      throw const NasClientException('Unexpected file listing response.');
    }
    return payload
        .whereType<Map<String, dynamic>>()
        .map(FileItem.fromJson)
        .toList();
  }

  /// Builds an authenticated URL for downloading or streaming [relativePath].
  Uri buildFileUrl(String relativePath, {bool stream = false}) {
    final endpoint = stream ? '/api/stream' : '/api/download';
    return _buildApiUri(
      endpoint,
      extraQuery: <String, String>{'path': relativePath},
      includeAuthQuery: true,
    );
  }

  /// Fetches up to [maxBytes] of a text file for lightweight inline preview.
  Future<String> fetchTextPreview(
    String relativePath, {
    int maxBytes = 256 * 1024,
  }) async {
    final link = _requireLink();
    final uri = _buildApiUri(
      '/api/download',
      extraQuery: <String, String>{'path': relativePath},
    );

    try {
      final request = await _httpClient.getUrl(uri);
      _applyAuthHeaders(request, link);
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        final errBody = await utf8.decodeStream(response);
        throw _errorFromResponse(response.statusCode, errBody);
      }

      final builder = BytesBuilder(copy: false);
      await for (final chunk in response) {
        final remaining = maxBytes - builder.length;
        if (remaining <= 0) break;
        if (chunk.length <= remaining) {
          builder.add(chunk);
        } else {
          builder.add(chunk.sublist(0, remaining));
          break;
        }
      }
      return utf8.decode(builder.takeBytes(), allowMalformed: true);
    } on NasClientException {
      rethrow;
    } on SocketException catch (e) {
      throw NasClientException('Connection lost: ${e.message}');
    }
  }

  /// Streams [relativePath] directly to [destination] on disk.
  Future<void> downloadToFile(
    String relativePath,
    File destination, {
    DownloadProgressCallback? onProgress,
  }) async {
    final link = _requireLink();
    final uri = _buildApiUri(
      '/api/download',
      extraQuery: <String, String>{'path': relativePath},
    );

    IOSink? sink;
    try {
      final request = await _httpClient.getUrl(uri);
      _applyAuthHeaders(request, link);
      final response = await request.close();

      if (response.statusCode != HttpStatus.ok) {
        final errBody = await utf8.decodeStream(response);
        throw _errorFromResponse(response.statusCode, errBody);
      }

      final totalBytes = response.contentLength >= 0
          ? response.contentLength
          : null;
      var receivedBytes = 0;

      await destination.parent.create(recursive: true);
      sink = destination.openWrite();

      await for (final chunk in response) {
        sink.add(chunk);
        receivedBytes += chunk.length;
        onProgress?.call(receivedBytes, totalBytes);
      }

      await sink.flush();
      await sink.close();
      sink = null;
    } on NasClientException {
      await _cleanupFailedSink(sink, destination);
      rethrow;
    } on SocketException catch (e) {
      await _cleanupFailedSink(sink, destination);
      throw NasClientException('Download failed: ${e.message}');
    } catch (e) {
      await _cleanupFailedSink(sink, destination);
      throw NasClientException('Download failed: $e');
    }
  }

  /// Downloads [relativePath] into memory (used for mobile save/export sheets).
  Future<Uint8List> downloadToBytes(
    String relativePath, {
    DownloadProgressCallback? onProgress,
  }) async {
    final link = _requireLink();
    final uri = _buildApiUri(
      '/api/download',
      extraQuery: <String, String>{'path': relativePath},
    );

    try {
      final request = await _httpClient.getUrl(uri);
      _applyAuthHeaders(request, link);
      final response = await request.close();

      if (response.statusCode != HttpStatus.ok) {
        final errBody = await utf8.decodeStream(response);
        throw _errorFromResponse(response.statusCode, errBody);
      }

      final totalBytes = response.contentLength >= 0
          ? response.contentLength
          : null;
      var receivedBytes = 0;
      final builder = BytesBuilder(copy: false);

      await for (final chunk in response) {
        builder.add(chunk);
        receivedBytes += chunk.length;
        onProgress?.call(receivedBytes, totalBytes);
      }

      return builder.takeBytes();
    } on NasClientException {
      rethrow;
    } on SocketException catch (e) {
      throw NasClientException('Download failed: ${e.message}');
    } catch (e) {
      throw NasClientException('Download failed: $e');
    }
  }

  /// Disconnects from the active room and revokes any session token best-effort.
  Future<void> disconnect() async {
    final link = _activeLink;
    final token = _authToken;
    _activeLink = null;
    _authToken = null;

    if (link != null && token != null && token.isNotEmpty) {
      try {
        final uri = _buildUriForLink(link, '/api/auth/logout');
        final request = await _httpClient.postUrl(uri);
        if (link.roomToken.isNotEmpty) {
          request.headers.set('x-room-token', link.roomToken);
        }
        request.headers.set('authorization', 'Bearer $token');
        final response = await request.close();
        await response.drain<void>();
      } catch (_) {
        // Best-effort logout when disconnecting.
      }
    }
    await _closeUdpTunnel();
  }

  /// Releases the underlying HTTP client and any active UDP tunnel.
  void dispose() {
    unawaited(_closeUdpTunnel());
    _httpClient.close(force: true);
  }

  ParsedShareLink _requireLink() {
    final link = _activeLink;
    if (link == null) {
      throw const NasClientException('Not connected to an AnyLAN host.');
    }
    return link;
  }

  Uri _buildApiUri(
    String endpoint, {
    Map<String, String>? extraQuery,
    bool includeAuthQuery = false,
  }) {
    final link = _requireLink();
    return _buildUriForLink(
      link,
      endpoint,
      extraQuery: extraQuery,
      authToken: includeAuthQuery ? _authToken : null,
    );
  }

  static Uri _buildUriForLink(
    ParsedShareLink link,
    String endpoint, {
    Map<String, String>? extraQuery,
    String? authToken,
  }) {
    final basePath = link.baseUri.path;
    final fullPath = basePath.isEmpty ? endpoint : '$basePath$endpoint';
    final query = <String, String>{};
    if (link.roomToken.isNotEmpty) {
      query['token'] = link.roomToken;
    }
    if (authToken != null && authToken.isNotEmpty) {
      query['auth'] = authToken;
    }
    if (extraQuery != null) {
      query.addAll(extraQuery);
    }
    return link.baseUri.replace(
      path: fullPath,
      queryParameters: query.isEmpty ? null : query,
    );
  }

  void _applyAuthHeaders(HttpClientRequest request, ParsedShareLink link) {
    if (link.roomToken.isNotEmpty) {
      request.headers.set('x-room-token', link.roomToken);
    }
    final token = _authToken;
    if (token != null && token.isNotEmpty) {
      request.headers.set('authorization', 'Bearer $token');
    }
  }

  Future<dynamic> _getJson(Uri uri) async {
    final link = _requireLink();
    try {
      final request = await _httpClient.getUrl(uri);
      _applyAuthHeaders(request, link);
      final response = await request.close();
      final body = await utf8.decodeStream(response);

      if (response.statusCode != HttpStatus.ok) {
        throw _errorFromResponse(response.statusCode, body);
      }

      return jsonDecode(body);
    } on NasClientException {
      rethrow;
    } on FormatException {
      throw const NasClientException('Invalid JSON returned by host.');
    } on SocketException catch (e) {
      throw NasClientException('Cannot reach host: ${e.message}');
    } on HttpException catch (e) {
      throw NasClientException('HTTP error: ${e.message}');
    }
  }

  static NasClientException _errorFromResponse(int statusCode, String body) {
    final decoded = _tryDecodeJson(body);
    if (decoded is Map<String, dynamic>) {
      final msg = decoded['error'] as String?;
      if (msg != null && msg.isNotEmpty) {
        return NasClientException(msg, statusCode: statusCode);
      }
    }
    return NasClientException(
      'Host returned HTTP $statusCode',
      statusCode: statusCode,
    );
  }

  static dynamic _tryDecodeJson(String raw) {
    if (raw.isEmpty) return null;
    try {
      return jsonDecode(raw);
    } catch (_) {
      return null;
    }
  }

  static Future<void> _cleanupFailedSink(IOSink? sink, File destination) async {
    try {
      await sink?.close();
    } catch (_) {}
    try {
      if (destination.existsSync()) {
        destination.deleteSync();
      }
    } catch (_) {}
  }
}
