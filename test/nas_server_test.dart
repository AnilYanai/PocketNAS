import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:pocket_nas/models/room_config.dart';
import 'package:pocket_nas/models/sync_message.dart';
import 'package:pocket_nas/server/nas_server.dart';
import 'package:pocket_nas/services/network_service.dart';

void main() {
  late Directory tempDir;
  late NasServer server;

  Future<Uint8List?> mockAssetLoader(String assetPath) async {
    if (assetPath == 'assets/web/index.html') {
      return Uint8List.fromList(utf8.encode('<html><body>PocketNAS</body></html>'));
    }
    return null;
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('pocketnas_server_test_');
    await File(p.join(tempDir.path, 'video.mp4'))
        .writeAsBytes(List<int>.generate(64, (i) => i));
    server = NasServer(assetLoader: mockAssetLoader);
  });

  tearDown(() async {
    await server.dispose();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<HttpClientResponse> httpGet(
    int port,
    String pathAndQuery, {
    Map<String, String>? headers,
  }) async {
    final client = HttpClient();
    final req = await client.get('127.0.0.1', port, pathAndQuery);
    headers?.forEach(req.headers.set);
    final resp = await req.close();
    client.close(force: false);
    return resp;
  }

  Future<({int statusCode, String body})> httpPostJson(
    int port,
    String pathAndQuery,
    Map<String, dynamic> payload,
  ) async {
    final client = HttpClient();
    final req = await client.post('127.0.0.1', port, pathAndQuery);
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode(payload));
    final resp = await req.close();
    final body = await utf8.decodeStream(resp);
    client.close(force: false);
    return (statusCode: resp.statusCode, body: body);
  }

  group('AuthMiddleware + HTTP integration', () {
    test('Open mode allows access with valid roomToken and rejects missing/old token', () async {
      final config = RoomConfig(
        port: 0,
        rootPath: tempDir.path,
        roomToken: 'secret-room-1',
      );
      final port = await server.start(config);

      // Valid room token passes immediately without login.
      final okResp = await httpGet(port, '/api/files?token=secret-room-1');
      expect(okResp.statusCode, HttpStatus.ok);
      await okResp.drain<void>();

      // Missing or wrong token is rejected with 401.
      final badResp = await httpGet(port, '/api/files?token=wrong-token');
      expect(badResp.statusCode, HttpStatus.unauthorized);
      await badResp.drain<void>();

      // Rotating token kicks old links immediately.
      await server.updateConfigLive(config.copyWith(roomToken: 'secret-room-2'));
      final oldLinkResp = await httpGet(port, '/api/files?token=secret-room-1');
      expect(oldLinkResp.statusCode, HttpStatus.unauthorized);
      await oldLinkResp.drain<void>();

      final newLinkResp = await httpGet(port, '/api/files?token=secret-room-2');
      expect(newLinkResp.statusCode, HttpStatus.ok);
      await newLinkResp.drain<void>();
    });

    test('Protected mode requires PIN login and issues authToken for API & streaming', () async {
      final config = RoomConfig(
        port: 0,
        rootPath: tempDir.path,
        roomToken: 'room-1',
        passwordHash: RoomConfig.hashPassword('4242'),
      );
      final port = await server.start(config);

      // Unauthenticated request fails even with valid roomToken.
      final unauthResp = await httpGet(port, '/api/files?token=room-1');
      expect(unauthResp.statusCode, HttpStatus.unauthorized);
      await unauthResp.drain<void>();

      // Wrong PIN fails.
      final wrongLogin = await httpPostJson(
        port,
        '/api/auth/login?token=room-1',
        <String, dynamic>{'password': '0000'},
      );
      expect(wrongLogin.statusCode, HttpStatus.unauthorized);

      // Correct PIN issues authToken.
      final login = await httpPostJson(
        port,
        '/api/auth/login?token=room-1',
        <String, dynamic>{'password': '4242'},
      );
      expect(login.statusCode, HttpStatus.ok);
      final authToken =
          (jsonDecode(login.body) as Map<String, dynamic>)['authToken'] as String;
      expect(authToken, isNotEmpty);

      // Issued authToken unlocks API and range streaming.
      final filesResp = await httpGet(
        port,
        '/api/files?token=room-1&auth=$authToken',
      );
      expect(filesResp.statusCode, HttpStatus.ok);
      await filesResp.drain<void>();
    });
  });

  group('WebSocket SyncHub integration', () {
    test('sends initial state, tracks peer_count, and enforces Host Only vs Everyone', () async {
      final config = RoomConfig(
        port: 0,
        rootPath: tempDir.path,
        roomToken: 'ws-room',
        allowControlByAll: false,
      );
      final port = await server.start(config);

      // Host preloads video and starts playback at 12.5s.
      server.syncHub.hostLoad('video.mp4', autoPlay: true);
      server.syncHub.hostSeek(12.5);

      final guestWs = await WebSocket.connect(
        'ws://127.0.0.1:$port/ws?token=ws-room',
      );
      final guestQueue = StreamIterator<dynamic>(guestWs);

      // First message on join is full authoritative state.
      expect(await guestQueue.moveNext(), isTrue);
      final initMsg =
          jsonDecode(guestQueue.current as String) as Map<String, dynamic>;
      expect(initMsg['type'], SyncEventType.state);
      expect(initMsg['currentFile'], 'video.mp4');
      expect(initMsg['isPlaying'], isTrue);
      expect(initMsg['position'], 12.5);
      expect(initMsg['controllerMode'], 'host_only');
      expect(initMsg['isHost'], isFalse);

      // Next message is peer_count = 1.
      expect(await guestQueue.moveNext(), isTrue);
      final peerMsg =
          jsonDecode(guestQueue.current as String) as Map<String, dynamic>;
      expect(peerMsg['type'], SyncEventType.peerCount);
      expect(peerMsg['peerCount'], 1);
      expect(server.syncHub.peerCountNotifier.value, 1);

      // Guest attempting pause in Host Only mode receives an error.
      guestWs.add(jsonEncode(<String, dynamic>{'type': SyncEventType.pause}));
      expect(await guestQueue.moveNext(), isTrue);
      final errMsg =
          jsonDecode(guestQueue.current as String) as Map<String, dynamic>;
      expect(errMsg['type'], SyncEventType.error);
      expect(server.syncHub.state.isPlaying, isTrue);

      // Switch to Everyone Can Control; guest pause now succeeds.
      await server.updateConfigLive(config.copyWith(allowControlByAll: true));
      expect(await guestQueue.moveNext(), isTrue);
      final modeMsg =
          jsonDecode(guestQueue.current as String) as Map<String, dynamic>;
      expect(modeMsg['type'], SyncEventType.controllerMode);
      expect(modeMsg['controllerMode'], 'everyone');

      guestWs.add(
        jsonEncode(<String, dynamic>{'type': SyncEventType.pause, 'position': 20.0}),
      );
      expect(await guestQueue.moveNext(), isTrue);
      final pauseMsg =
          jsonDecode(guestQueue.current as String) as Map<String, dynamic>;
      expect(pauseMsg['type'], SyncEventType.pause);
      expect(pauseMsg['isPlaying'], isFalse);
      expect(pauseMsg['position'], 20.0);

      // Rotating token kicks guest WebSocket with code 4001.
      await server.updateConfigLive(
        server.config.copyWith(roomToken: 'ws-room-2'),
      );
      await expectLater(guestQueue.moveNext(), completion(isFalse));
      expect(guestWs.closeCode, 4001);

      await guestWs.close();
    });

    test('host WebSocket retains control in Host Only mode via hostSecret', () async {
      final config = RoomConfig(
        port: 0,
        rootPath: tempDir.path,
        roomToken: 'ws-host-room',
        allowControlByAll: false,
      );
      final port = await server.start(config);
      final hostSecret = server.syncHub.hostSecret;

      final hostWs = await WebSocket.connect(
        'ws://127.0.0.1:$port/ws?token=ws-host-room&host=$hostSecret',
      );
      final hostQueue = StreamIterator<dynamic>(hostWs);

      expect(await hostQueue.moveNext(), isTrue);
      final initMsg =
          jsonDecode(hostQueue.current as String) as Map<String, dynamic>;
      expect(initMsg['isHost'], isTrue);

      // Drain peer_count.
      expect(await hostQueue.moveNext(), isTrue);

      hostWs.add(
        jsonEncode(<String, dynamic>{
          'type': SyncEventType.load,
          'currentFile': 'video.mp4',
          'isPlaying': true,
          'position': 0,
        }),
      );
      expect(await hostQueue.moveNext(), isTrue);
      final loadMsg =
          jsonDecode(hostQueue.current as String) as Map<String, dynamic>;
      expect(loadMsg['type'], SyncEventType.load);
      expect(loadMsg['currentFile'], 'video.mp4');
      expect(server.syncHub.state.isPlaying, isTrue);

      await hostWs.close();
    });
  });

  group('Bundled web client assets', () {
    test('serves index.html, styles.css, and app.js and blocks asset traversal', () async {
      final assetServer = NasServer(
        assetLoader: (assetPath) async {
          final file = File(assetPath);
          if (!await file.exists()) return null;
          return file.readAsBytes();
        },
      );
      final port = await assetServer.start(
        RoomConfig(port: 0, rootPath: tempDir.path, roomToken: 'web-test'),
      );

      try {
        final htmlResp = await httpGet(port, '/?token=web-test');
        expect(htmlResp.statusCode, HttpStatus.ok);
        expect(htmlResp.headers.contentType?.mimeType, 'text/html');
        final htmlBody = await utf8.decodeStream(htmlResp);
        expect(htmlBody, contains('PocketNAS'));

        final cssResp = await httpGet(port, '/styles.css');
        expect(cssResp.statusCode, HttpStatus.ok);
        expect(cssResp.headers.contentType?.mimeType, 'text/css');
        await cssResp.drain<void>();

        final jsResp = await httpGet(port, '/app.js');
        expect(jsResp.statusCode, HttpStatus.ok);
        expect(jsResp.headers.contentType?.mimeType, 'application/javascript');
        await jsResp.drain<void>();

        final badAssetResp = await httpGet(port, '/assets/..%2fpubspec.yaml');
        expect(badAssetResp.statusCode, HttpStatus.forbidden);
        await badAssetResp.drain<void>();
      } finally {
        await assetServer.dispose();
      }
    });
  });

  group('NetworkService URL formatting', () {
    test('formats IPv4, bracketed IPv6 without zone ID, and external URLs', () {
      expect(
        NetworkService.buildShareUrl(
          host: '192.168.1.10',
          port: 8080,
          roomToken: 'abc',
        ),
        'http://192.168.1.10:8080/?token=abc',
      );
      expect(
        NetworkService.buildShareUrl(
          host: '2001:db8::1%wlan0',
          port: 8080,
          roomToken: 'abc',
          isIpv6: true,
        ),
        'http://[2001:db8::1]:8080/?token=abc',
      );
      expect(
        NetworkService.buildShareUrl(
          host: '192.168.1.10',
          port: 8080,
          roomToken: 'abc',
          externalBaseUrl: 'https://nas.example.com/',
        ),
        'https://nas.example.com/?token=abc',
      );
    });
  });
}
