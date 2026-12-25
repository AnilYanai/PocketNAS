import 'dart:convert';
import 'dart:io';

import 'package:shelf/shelf.dart';

import '../models/room_config.dart';

/// Validates room tokens and password-issued session auth tokens for Shelf routes.
class AuthMiddleware {
  /// Creates an [AuthMiddleware] backed by an initial [RoomConfig].
  AuthMiddleware(RoomConfig config) : _config = config;

  RoomConfig _config;
  final Map<String, DateTime> _sessions = <String, DateTime>{};

  static const String _authCookieName = 'pocketnas_auth';
  static const String _tokenCookieName = 'pocketnas_token';
  static const Duration _sessionTtl = Duration(hours: 24);

  /// Updates the active [RoomConfig] and revokes sessions when security changes.
  void updateConfig(RoomConfig config, {bool revokeSessions = true}) {
    _config = config;
    if (revokeSessions) {
      _sessions.clear();
    }
  }

  /// Revokes all active password-authenticated browser sessions.
  void revokeAllSessions() => _sessions.clear();

  /// Returns `true` if the incoming [request] carries the active room token.
  ///
  /// When `roomToken` on [RoomConfig] is empty, token checks are bypassed.
  bool isRoomTokenValid(Request request) {
    final expected = _config.roomToken;
    if (expected.isEmpty) {
      return true;
    }
    final provided = extractRoomToken(request);
    if (provided == null) {
      return false;
    }
    return _constantTimeEquals(utf8.encode(expected), utf8.encode(provided));
  }

  /// Returns `true` if the request is allowed past password protection.
  bool isAuthenticated(Request request) {
    if (!_config.isProtected) {
      return true;
    }
    final sessionToken = extractAuthToken(request);
    if (sessionToken == null || sessionToken.isEmpty) {
      return false;
    }
    final expiresAt = _sessions[sessionToken];
    if (expiresAt == null) {
      return false;
    }
    if (DateTime.now().isAfter(expiresAt)) {
      _sessions.remove(sessionToken);
      return false;
    }
    return true;
  }

  /// Shelf [Middleware] protecting API, download, stream, and WebSocket routes.
  Middleware get middleware {
    return (Handler innerHandler) {
      return (Request request) async {
        final path = request.url.path;

        // Public web client shell and auth endpoints remain reachable so the
        // browser can render the PIN prompt or "invalid link" screen.
        if (!_requiresProtection(path)) {
          return innerHandler(request);
        }

        if (!isRoomTokenValid(request)) {
          return Response(
            HttpStatus.unauthorized,
            body: jsonEncode(<String, String>{
              'error': 'Invalid or expired room token',
            }),
            headers: const <String, String>{
              'Content-Type': 'application/json; charset=utf-8',
            },
          );
        }

        if (!isAuthenticated(request)) {
          return Response(
            HttpStatus.unauthorized,
            body: jsonEncode(<String, String>{
              'error': 'Authentication required',
            }),
            headers: const <String, String>{
              'Content-Type': 'application/json; charset=utf-8',
            },
          );
        }

        return innerHandler(request);
      };
    };
  }

  /// `GET /api/auth/status` handler reporting link validity & login state.
  Response handleStatus(Request request) {
    final tokenValid = isRoomTokenValid(request);
    final authenticated = tokenValid && isAuthenticated(request);
    return Response.ok(
      jsonEncode(<String, dynamic>{
        'tokenValid': tokenValid,
        'protected': _config.isProtected,
        'authenticated': authenticated,
      }),
      headers: const <String, String>{
        'Content-Type': 'application/json; charset=utf-8',
        'Cache-Control': 'no-store',
      },
    );
  }

  /// `POST /api/auth/login` handler verifying PIN/password and issuing a token.
  Future<Response> handleLogin(Request request) async {
    if (!isRoomTokenValid(request)) {
      return Response(
        HttpStatus.unauthorized,
        body: jsonEncode(<String, String>{
          'error': 'Invalid or expired room token',
        }),
        headers: const <String, String>{
          'Content-Type': 'application/json; charset=utf-8',
        },
      );
    }

    if (!_config.isProtected) {
      return Response.ok(
        jsonEncode(<String, dynamic>{'authenticated': true}),
        headers: const <String, String>{
          'Content-Type': 'application/json; charset=utf-8',
        },
      );
    }

    String password = '';
    try {
      final rawBody = await request.readAsString();
      if (rawBody.isNotEmpty) {
        final decoded = jsonDecode(rawBody);
        if (decoded is Map<String, dynamic>) {
          password = decoded['password'] as String? ?? '';
        }
      }
    } on FormatException {
      return Response.badRequest(
        body: jsonEncode(<String, String>{'error': 'Malformed JSON payload'}),
        headers: const <String, String>{
          'Content-Type': 'application/json; charset=utf-8',
        },
      );
    }

    if (!_config.verifyPassword(password)) {
      return Response(
        HttpStatus.unauthorized,
        body: jsonEncode(<String, String>{'error': 'Incorrect PIN or password'}),
        headers: const <String, String>{
          'Content-Type': 'application/json; charset=utf-8',
        },
      );
    }

    _purgeExpiredSessions();
    final sessionToken = RoomConfig.generateToken(byteLength: 24);
    _sessions[sessionToken] = DateTime.now().add(_sessionTtl);

    return Response.ok(
      jsonEncode(<String, dynamic>{
        'authenticated': true,
        'authToken': sessionToken,
      }),
      headers: <String, String>{
        'Content-Type': 'application/json; charset=utf-8',
        'Set-Cookie':
            '$_authCookieName=$sessionToken; Path=/; HttpOnly; SameSite=Lax',
        'Cache-Control': 'no-store',
      },
    );
  }

  /// `POST /api/auth/logout` handler revoking the caller's session token.
  Response handleLogout(Request request) {
    final sessionToken = extractAuthToken(request);
    if (sessionToken != null) {
      _sessions.remove(sessionToken);
    }
    return Response.ok(
      jsonEncode(<String, bool>{'authenticated': false}),
      headers: const <String, String>{
        'Content-Type': 'application/json; charset=utf-8',
        'Set-Cookie':
            '$_authCookieName=; Path=/; Max-Age=0; HttpOnly; SameSite=Lax',
      },
    );
  }

  /// Extracts a room token from query params, headers, or cookies.
  static String? extractRoomToken(Request request) {
    return request.url.queryParameters['token'] ??
        request.headers['x-room-token'] ??
        _readCookie(request, _tokenCookieName);
  }

  /// Extracts a session auth token from query params, Bearer header, or cookie.
  static String? extractAuthToken(Request request) {
    final queryAuth = request.url.queryParameters['auth'];
    if (queryAuth != null && queryAuth.isNotEmpty) {
      return queryAuth;
    }

    final authHeader = request.headers['authorization'];
    if (authHeader != null &&
        authHeader.toLowerCase().startsWith('bearer ')) {
      return authHeader.substring(7).trim();
    }

    return _readCookie(request, _authCookieName);
  }

  static bool _requiresProtection(String path) {
    if (path == 'api/auth/status' ||
        path == 'api/auth/login' ||
        path == 'api/auth/logout') {
      return false;
    }
    return path.startsWith('api/') ||
        path.startsWith('ext/') ||
        path.startsWith('supernode/') ||
        path == 'ws';
  }

  static String? _readCookie(Request request, String name) {
    final cookieHeader = request.headers['cookie'];
    if (cookieHeader == null || cookieHeader.isEmpty) {
      return null;
    }
    for (final part in cookieHeader.split(';')) {
      final idx = part.indexOf('=');
      if (idx <= 0) continue;
      final key = part.substring(0, idx).trim();
      if (key == name) {
        return Uri.decodeComponent(part.substring(idx + 1).trim());
      }
    }
    return null;
  }

  void _purgeExpiredSessions() {
    final now = DateTime.now();
    _sessions.removeWhere((_, expiry) => now.isAfter(expiry));
  }

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}
