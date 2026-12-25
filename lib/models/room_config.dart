import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// Immutable configuration for a PocketNAS host room and transport bindings.
class RoomConfig {
  /// Creates a [RoomConfig].
  const RoomConfig({
    this.port = 8080,
    this.rootPath,
    this.selectedFiles = const <String>[],
    required this.roomToken,
    this.passwordHash,
    this.allowControlByAll = false,
    this.enableIpv6 = true,
    this.externalBaseUrl,
  });

  /// Generates a default initial configuration with a fresh random room token.
  factory RoomConfig.initial({int port = 8080}) {
    return RoomConfig(
      port: port,
      roomToken: generateToken(),
    );
  }

  /// TCP port the embedded HTTP/WebSocket server binds to (`0` = ephemeral).
  final int port;

  /// Shared directory root path (used on Linux/Windows/macOS/Android).
  final String? rootPath;

  /// Explicit list of shared file paths (used for multi-file fallback on iOS/Android).
  final List<String> selectedFiles;

  /// Secret token appended to shareable URLs (`?token=...`).
  final String roomToken;

  /// Salted SHA-256 hash (`<salt>:<hex>`) when password protection is enabled.
  ///
  /// When `null` or empty, the room runs in Open/Anonymous mode.
  final String? passwordHash;

  /// When `true`, all connected clients may trigger load/play/pause/seek.
  final bool allowControlByAll;

  /// Whether the server should bind dual-stack IPv6 (when supported) and show IPv6 URLs.
  final bool enableIpv6;

  /// Optional external tunnel base URL (e.g. Cloudflare Tunnel or Tailscale).
  final String? externalBaseUrl;

  /// Whether a room PIN/password is currently required.
  bool get isProtected => passwordHash != null && passwordHash!.isNotEmpty;

  /// Whether at least a directory or one file has been selected to share.
  bool get hasSharedContent =>
      (rootPath != null && rootPath!.isNotEmpty) || selectedFiles.isNotEmpty;

  /// Generates a cryptographically secure URL-safe random token.
  static String generateToken({int byteLength = 18}) {
    final random = Random.secure();
    final bytes = List<int>.generate(byteLength, (_) => random.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  /// Produces a salted SHA-256 hash string for storing a room PIN/password.
  static String hashPassword(String plainPassword) {
    final salt = generateToken(byteLength: 12);
    final digest = sha256.convert(utf8.encode('$salt:$plainPassword'));
    return '$salt:${digest.toString()}';
  }

  /// Verifies [candidatePassword] against [passwordHash] in constant time.
  bool verifyPassword(String candidatePassword) {
    final stored = passwordHash;
    if (stored == null || stored.isEmpty) {
      return true;
    }
    final parts = stored.split(':');
    if (parts.length != 2) {
      return false;
    }
    final salt = parts[0];
    final expectedHex = parts[1];
    final actualHex =
        sha256.convert(utf8.encode('$salt:$candidatePassword')).toString();
    return _constantTimeEquals(utf8.encode(expectedHex), utf8.encode(actualHex));
  }

  /// Returns a modified copy of this configuration.
  RoomConfig copyWith({
    int? port,
    String? rootPath,
    bool clearRootPath = false,
    List<String>? selectedFiles,
    String? roomToken,
    String? passwordHash,
    bool clearPassword = false,
    bool? allowControlByAll,
    bool? enableIpv6,
    String? externalBaseUrl,
    bool clearExternalBaseUrl = false,
  }) {
    return RoomConfig(
      port: port ?? this.port,
      rootPath: clearRootPath ? null : (rootPath ?? this.rootPath),
      selectedFiles: selectedFiles ?? this.selectedFiles,
      roomToken: roomToken ?? this.roomToken,
      passwordHash: clearPassword ? null : (passwordHash ?? this.passwordHash),
      allowControlByAll: allowControlByAll ?? this.allowControlByAll,
      enableIpv6: enableIpv6 ?? this.enableIpv6,
      externalBaseUrl: clearExternalBaseUrl
          ? null
          : (externalBaseUrl ?? this.externalBaseUrl),
    );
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
