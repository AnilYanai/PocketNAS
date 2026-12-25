import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';

import '../core/extension_registry.dart';
import '../core/stun_client.dart';
import '../core/udp_tunnel.dart';
import '../models/room_config.dart';
import '../models/sync_message.dart';
import 'auth_middleware.dart';
import 'file_handler.dart';
import 'port_bridge_handler.dart';
import 'supernode_hub.dart';
import 'sync_hub.dart';

/// Callback loading bundled static web assets (`assets/web/...`).
typedef WebAssetLoader = Future<Uint8List?> Function(String assetPath);

/// Embedded Shelf HTTP + WebSocket base node hosting modular PocketNAS extensions.
class NasServer {
  /// Creates a [NasServer] instance.
  NasServer({
    RoomConfig? initialConfig,
    WebAssetLoader? assetLoader,
    ExtensionRegistry? extensions,
  })  : _config = initialConfig ?? RoomConfig.initial(),
        _assetLoader = assetLoader ?? _defaultRootBundleLoader,
        _extensions = extensions ?? ExtensionRegistry() {
    _auth = AuthMiddleware(_config);
    _syncHub = SyncHub(
      controllerMode: _config.allowControlByAll
          ? ControllerMode.everyone
          : ControllerMode.hostOnly,
    );
    _supernodeHub = SupernodeHub();
    _portBridgeHandler = PortBridgeHandler(_extensions);
    _fileHandler = FileHandler(
      rootPath: _config.rootPath,
      selectedFiles: _config.selectedFiles,
    );
  }

  RoomConfig _config;
  final WebAssetLoader _assetLoader;
  final ExtensionRegistry _extensions;
  late final AuthMiddleware _auth;
  late final SyncHub _syncHub;
  late final SupernodeHub _supernodeHub;
  late final PortBridgeHandler _portBridgeHandler;
  final UdpTunnelServer _udpTunnel = UdpTunnelServer();
  late FileHandler _fileHandler;

  HttpServer? _httpServer;

  /// Current active configuration.
  RoomConfig get config => _config;

  /// Pluggable extension registry for this node.
  ExtensionRegistry get extensions => _extensions;

  /// WebSocket sync hub managing room playback state and viewers.
  SyncHub get syncHub => _syncHub;

  /// Supernode signaling & fallback relay hub for CGNAT peers.
  SupernodeHub get supernodeHub => _supernodeHub;

  /// Persistent UDP hole-punching tunnel server bridging external peers to HTTP.
  UdpTunnelServer get udpTunnel => _udpTunnel;

  /// Authentication middleware and session store.
  AuthMiddleware get auth => _auth;

  /// Whether the HTTP server socket is actively listening.
  bool get isRunning => _httpServer != null;

  /// Actual bound TCP port (useful when configured with `port: 0`).
  int? get boundPort => _httpServer?.port;

  /// Starts listening with [config] (restarts if already running).
  Future<int> start(RoomConfig config) async {
    await stop();
    _applyConfig(config, revokeSessions: true);

    final pipeline = const Pipeline()
        .addMiddleware(_corsAndSecurityHeaders())
        .addMiddleware(_auth.middleware)
        .addHandler(_buildRouter().call);

    final server = await _bindServer(_config.port, _config.enableIpv6);
    _httpServer = server;
    shelf_io.serveRequests(server, pipeline);
    return server.port;
  }

  /// Starts the persistent UDP tunnel (with optional STUN keep-alive) for [boundPort].
  Future<StunProbeResult> startUdpTunnel({
    bool enableStun = true,
    int bindPort = 0,
  }) async {
    final targetPort = boundPort ?? _config.port;
    return _udpTunnel.start(
      targetPort: targetPort,
      roomToken: _config.roomToken,
      bindPort: bindPort,
      enableStun: enableStun,
    );
  }

  /// Stops the HTTP server, UDP tunnel, and closes all WebSocket clients.
  Future<void> stop() async {
    await _udpTunnel.stop();
    await _syncHub.closeAll();
    await _supernodeHub.closeAll();
    final server = _httpServer;
    _httpServer = null;
    if (server != null) {
      await server.close(force: true);
    }
    _auth.revokeAllSessions();
  }

  /// Updates shared folder/files or security live without rebinding the port.
  Future<void> updateConfigLive(
    RoomConfig next, {
    bool kickGuestsOnSecurityChange = true,
  }) async {
    final securityChanged = next.roomToken != _config.roomToken ||
        next.passwordHash != _config.passwordHash;
    _applyConfig(next, revokeSessions: securityChanged);

    if (securityChanged && kickGuestsOnSecurityChange) {
      await _syncHub.kickGuests();
    }
  }

  void _applyConfig(RoomConfig next, {required bool revokeSessions}) {
    _config = next;
    _auth.updateConfig(next, revokeSessions: revokeSessions);
    _udpTunnel.updateRoomToken(next.roomToken);
    _fileHandler = FileHandler(
      rootPath: next.rootPath,
      selectedFiles: next.selectedFiles,
    );
    _syncHub.setControllerMode(
      next.allowControlByAll
          ? ControllerMode.everyone
          : ControllerMode.hostOnly,
    );
  }

  Router _buildRouter() {
    final router = Router();

    // Bundled offline web client.
    router.get('/', (Request req) => _serveWebAsset('assets/web/index.html'));
    router.get('/index.html', (Request req) => _serveWebAsset('assets/web/index.html'));
    router.get('/styles.css', (Request req) => _serveWebAsset('assets/web/styles.css'));
    router.get('/app.js', (Request req) => _serveWebAsset('assets/web/app.js'));
    router.get('/assets/<file|.*>', (Request req, String file) {
      if (file.contains('..') || file.contains('\x00')) {
        return Response.forbidden('Invalid asset path');
      }
      return _serveWebAsset('assets/web/$file');
    });

    // Authentication endpoints.
    router.get('/api/auth/status', _auth.handleStatus);
    router.post('/api/auth/login', _auth.handleLogin);
    router.post('/api/auth/logout', _auth.handleLogout);

    // Base node extension capabilities.
    router.get('/api/extensions', (Request req) {
      return Response.ok(
        jsonEncode(_extensions.toCapabilityJson()),
        headers: const <String, String>{
          'Content-Type': 'application/json; charset=utf-8',
          'Cache-Control': 'no-store',
        },
      );
    });

    // Extension 1: File NAS & HTTP 206 streaming.
    router.get('/api/files', (Request req) {
      if (!_extensions.isEnabled(PocketExtensionId.fileNas)) {
        return _extensionDisabled('File NAS extension is disabled.');
      }
      return _fileHandler.handleListFiles(req);
    });
    router.get('/api/download', (Request req) {
      if (!_extensions.isEnabled(PocketExtensionId.fileNas)) {
        return _extensionDisabled('File NAS extension is disabled.');
      }
      return _fileHandler.handleDownload(req);
    });
    router.get('/api/stream', (Request req) {
      if (!_extensions.isEnabled(PocketExtensionId.fileNas)) {
        return _extensionDisabled('File NAS extension is disabled.');
      }
      return _fileHandler.handleStream(req);
    });

    // Extension 2: Real-time WebSocket watch-party endpoint.
    router.get('/ws', (Request req) {
      if (!_extensions.isEnabled(PocketExtensionId.watchParty)) {
        return _extensionDisabled('Watch Party extension is disabled.');
      }
      return _syncHub.buildHandler()(req);
    });

    // Extension 3: Supernode signaling & fallback relay for CGNAT peers.
    router.get('/supernode/ws', (Request req) {
      if (!_extensions.isEnabled(PocketExtensionId.supernode)) {
        return _extensionDisabled('Supernode extension is disabled.');
      }
      return _supernodeHub.buildHandler()(req);
    });

    // Extension 4: Local Port Bridge proxy to 127.0.0.1 services.
    router.all('/ext/bridge/<bridgeId>', (Request req, String bridgeId) {
      return _portBridgeHandler.handleProxy(req, bridgeId);
    });
    router.all(
      '/ext/bridge/<bridgeId>/<rest|.*>',
      (Request req, String bridgeId, String rest) {
        return _portBridgeHandler.handleProxy(req, bridgeId, rest);
      },
    );

    return router;
  }

  static Response _extensionDisabled(String message) {
    return Response(
      HttpStatus.serviceUnavailable,
      body: jsonEncode(<String, String>{'error': message}),
      headers: const <String, String>{
        'Content-Type': 'application/json; charset=utf-8',
      },
    );
  }

  Future<Response> _serveWebAsset(String assetPath) async {
    final bytes = await _assetLoader(assetPath);
    if (bytes == null) {
      return Response.notFound('Asset not found: $assetPath');
    }
    final contentType = _webAssetContentType(assetPath);
    return Response.ok(
      bytes,
      headers: <String, String>{
        'Content-Type': contentType,
        'Cache-Control': 'no-cache',
      },
    );
  }

  static String _webAssetContentType(String assetPath) {
    if (assetPath.endsWith('.html')) return 'text/html; charset=utf-8';
    if (assetPath.endsWith('.css')) return 'text/css; charset=utf-8';
    if (assetPath.endsWith('.js')) return 'application/javascript; charset=utf-8';
    if (assetPath.endsWith('.svg')) return 'image/svg+xml';
    if (assetPath.endsWith('.png')) return 'image/png';
    return FileHandler.resolveMimeType(assetPath);
  }

  static Future<HttpServer> _bindServer(int port, bool enableIpv6) async {
    if (enableIpv6) {
      try {
        // Dual-stack IPv6 accepts both IPv4-mapped and native IPv6 clients.
        return await HttpServer.bind(
          InternetAddress.anyIPv6,
          port,
          v6Only: false,
        );
      } on SocketException {
        // Fall back to IPv4 if host kernel or interface disables IPv6.
      }
    }
    return HttpServer.bind(InternetAddress.anyIPv4, port);
  }

  static Middleware _corsAndSecurityHeaders() {
    return (Handler innerHandler) {
      return (Request request) async {
        final response = await innerHandler(request);
        return response.change(
          headers: const <String, String>{
            'X-Content-Type-Options': 'nosniff',
          },
        );
      };
    };
  }

  static Future<Uint8List?> _defaultRootBundleLoader(String assetPath) async {
    try {
      final data = await rootBundle.load(assetPath);
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } catch (_) {
      return null;
    }
  }

  /// Releases resources owned by the server.
  Future<void> dispose() async {
    await stop();
    await _supernodeHub.dispose();
    _syncHub.dispose();
  }
}
