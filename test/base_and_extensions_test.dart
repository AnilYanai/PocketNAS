import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:qr_flutter/qr_flutter.dart';
import 'package:web_socket_channel/io.dart';

import 'package:pocket_nas/core/extension_registry.dart';
import 'package:pocket_nas/core/stun_client.dart';
import 'package:pocket_nas/core/upnp_mapper.dart';
import 'package:pocket_nas/models/room_config.dart';
import 'package:pocket_nas/server/nas_server.dart';
import 'package:pocket_nas/services/nas_client.dart';
import 'package:pocket_nas/services/network_service.dart';
import 'package:pocket_nas/services/qr_decoder_service.dart';

void main() {
  group('StunClient packet codec', () {
    test('builds Binding Request and parses XOR-MAPPED-ADDRESS IPv4 response', () {
      final txId = Uint8List.fromList(List<int>.generate(12, (i) => i + 1));
      final req = StunClient.buildBindingRequest(txId);
      expect(req.length, 20);
      expect(req[0], 0x00);
      expect(req[1], 0x01);

      // Construct RFC 5389 response for 203.0.113.5 : 51422
      const magicCookie = 0x2112A442;
      const targetPort = 51422;
      const targetIp = (203 << 24) | (0 << 16) | (113 << 8) | 5;

      final resp = ByteData(32);
      resp.setUint16(0, 0x0101, Endian.big); // Binding Success
      resp.setUint16(2, 12, Endian.big); // Attribute bytes
      resp.setUint32(4, magicCookie, Endian.big);
      final raw = resp.buffer.asUint8List();
      raw.setRange(8, 20, txId);

      // XOR-MAPPED-ADDRESS (type 0x0020, len 8)
      resp.setUint16(20, 0x0020, Endian.big);
      resp.setUint16(22, 8, Endian.big);
      resp.setUint8(24, 0x00);
      resp.setUint8(25, 0x01); // IPv4
      resp.setUint16(26, targetPort ^ (magicCookie >> 16), Endian.big);
      resp.setUint32(28, targetIp ^ magicCookie, Endian.big);

      final parsed = StunClient.parseBindingResponse(raw, txId);
      expect(parsed, ('203.0.113.5', 51422));

      final anyParsed = StunClient.parseBindingResponseAny(raw);
      expect(anyParsed?.$2, '203.0.113.5');
      expect(anyParsed?.$3, 51422);

      final changeReq = StunClient.buildBindingRequest(
        txId,
        changeIp: true,
        changePort: true,
      );
      expect(changeReq.length, 28);
      expect(changeReq[27], 0x06);
    });
  });

  group('UpnpMapper XML parsing', () {
    test('extracts WANIPConnection controlURL from router XML', () {
      const xml = '''
<root>
  <device>
    <serviceList>
      <service>
        <serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType>
        <controlURL>/ctl/IPConn</controlURL>
      </service>
    </serviceList>
  </device>
</root>
''';
      final result = UpnpMapper.parseWanServiceFromXml(
        Uri.parse('http://192.168.1.1:5000/rootDesc.xml'),
        xml,
      );
      expect(result, isNotNull);
      expect(result!.controlUrl.toString(), 'http://192.168.1.1:5000/ctl/IPConn');
      expect(result.serviceType, 'urn:schemas-upnp-org:service:WANIPConnection:1');
    });
  });

  group('Multi-route & Extensions integration', () {
    late NasServer server;
    late HttpServer targetService;
    late NasClient client;

    setUp(() async {
      targetService = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      targetService.listen((req) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.write('local-service:${req.uri.path}');
        await req.response.close();
      });

      server = NasServer();
      server.extensions.addBridge(
        PortBridgeRule(
          id: 'broadcast',
          name: 'Broadcast Server',
          targetPort: targetService.port,
        ),
      );
      client = NasClient();
    });

    tearDown(() async {
      client.dispose();
      await server.dispose();
      await targetService.close(force: true);
    });

    test('connectShortestRoute prioritizes LAN and fails over cleanly, plus Local Port Bridge', () async {
      final port = await server.start(
        RoomConfig(
          port: 0,
          roomToken: 'ext-tok',
        ),
      );

      final shareUrl = NetworkService.buildMultiRouteShareUrl(
        primaryBaseUrl: 'http://192.0.2.1:65432', // Unreachable TEST-NET IP
        roomToken: 'ext-tok',
        alternateBaseUrls: <String>['http://127.0.0.1:$port'],
      );
      final candidates = ParsedShareLink.parseCandidates(shareUrl);
      expect(candidates.first.baseUri.host, '127.0.0.1');

      // Also verify compact anylan:// invite packs LAN, IPv6, Public, STUN, and Tunnel.
      final invite = NetworkService.buildInviteCode(
        roomToken: 'ext-tok',
        port: port,
        lanIpv4: '127.0.0.1',
        ipv6: '2001:db8::50',
        publicIpv4: '192.0.2.1',
        publicPort: 65432,
        stunEndpoint: '192.0.2.1:51422',
      );
      expect(invite.startsWith('anylan://'), isTrue);
      final inviteCandidates = ParsedShareLink.parseCandidates(invite);
      expect(inviteCandidates.first.baseUri.host, '127.0.0.1');
      expect(inviteCandidates.map((c) => c.baseUri.host), contains('2001:db8::50'));
      expect(inviteCandidates.map((c) => c.baseUri.host), contains('192.0.2.1'));

      final status = await client.connectShortestRoute(candidates);
      expect(status.tokenValid, isTrue);

      final caps = await client.fetchExtensions();
      expect(caps.isEnabled(PocketExtensionId.fileNas), isTrue);
      expect(caps.isEnabled(PocketExtensionId.supernode), isTrue);
      expect(caps.bridges.length, 1);
      expect(caps.bridges.first.id, 'broadcast');

      // Open loopback bridge on Client -> proxies through Host to targetService!
      final loopback = await client.openLoopbackBridge(caps.bridges.first);
      try {
        final http = HttpClient();
        final req = await http.getUrl(Uri.parse('${loopback.localUrl}/hello'));
        final resp = await req.close();
        final body = await utf8.decodeStream(resp);
        http.close();
        expect(resp.statusCode, HttpStatus.ok);
        expect(body, 'local-service:/hello');
      } finally {
        await loopback.close();
      }

      // Disabling File NAS extension blocks /api/files with 503.
      server.extensions.setEnabled(PocketExtensionId.fileNas, false);
      await expectLater(
        client.listFiles(),
        throwsA(
          isA<NasClientException>().having((e) => e.statusCode, 'status', 503),
        ),
      );
    });

    test('SupernodeHub exchanges peer candidates and relays CGNAT payloads', () async {
      final port = await server.start(
        RoomConfig(
          port: 0,
          roomToken: 'super-tok',
        ),
      );

      final wsUri = Uri.parse('ws://127.0.0.1:$port/supernode/ws?token=super-tok');
      final peerA = IOWebSocketChannel.connect(wsUri);
      final peerB = IOWebSocketChannel.connect(wsUri);

      final msgsA = <Map<String, dynamic>>[];
      final msgsB = <Map<String, dynamic>>[];
      final gotRelayOnB = Completer<Map<String, dynamic>>();
      final gotTwoPeersOnA = Completer<void>();

      peerA.stream.listen((raw) {
        final m = jsonDecode(raw as String) as Map<String, dynamic>;
        msgsA.add(m);
        if (m['type'] == 'peers' &&
            (m['peers'] as List<dynamic>).length == 2 &&
            !gotTwoPeersOnA.isCompleted) {
          gotTwoPeersOnA.complete();
        }
      });
      peerB.stream.listen((raw) {
        final m = jsonDecode(raw as String) as Map<String, dynamic>;
        msgsB.add(m);
        if (m['type'] == 'relayed' && !gotRelayOnB.isCompleted) {
          gotRelayOnB.complete(m);
        }
      });

      // Wait briefly for welcome messages.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      peerA.sink.add(jsonEncode(<String, dynamic>{
        'type': 'register',
        'candidate': <String, dynamic>{
          'displayName': 'Friend A',
          'publicIp': '198.51.100.10',
          'publicPort': 40001,
          'natType': 'symmetricCgnat',
        },
      }));
      peerB.sink.add(jsonEncode(<String, dynamic>{
        'type': 'register',
        'candidate': <String, dynamic>{
          'displayName': 'Friend B',
          'publicIp': '198.51.100.20',
          'publicPort': 40002,
          'natType': 'symmetricCgnat',
        },
      }));

      await gotTwoPeersOnA.future.timeout(const Duration(seconds: 2));
      expect(server.supernodeHub.peerCountNotifier.value, 2);

      // Find Peer B's assigned peerId and relay a watch-party packet from A -> B.
      final peersMsg = msgsA.lastWhere((m) => m['type'] == 'peers');
      final peersList = (peersMsg['peers'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      final peerBId = peersList
          .firstWhere((p) => p['displayName'] == 'Friend B')['peerId'] as String;

      peerA.sink.add(jsonEncode(<String, dynamic>{
        'type': 'relay',
        'targetPeerId': peerBId,
        'channel': 'watch_party',
        'payload': <String, dynamic>{'action': 'play', 'pos': 12.5},
      }));

      final relayed = await gotRelayOnB.future.timeout(const Duration(seconds: 2));
      expect(relayed['channel'], 'watch_party');
      expect((relayed['payload'] as Map<String, dynamic>)['action'], 'play');

      await peerA.sink.close();
      await peerB.sink.close();
    });
  });

  group('QrDecoderService', () {
    test('decodes generated QR PNG screenshot (normal & inverted) and handles blank images', () {
      const expected = 'http://192.168.1.2:8080/?token=qr-test-tok';
      final qr = QrCode.fromData(
        data: expected,
        errorCorrectLevel: QrErrorCorrectLevel.M,
      );
      final qrImg = QrImage(qr);
      const scale = 6;
      const quiet = 4;
      final size = (qrImg.moduleCount + quiet * 2) * scale;
      final canvas = img.Image(width: size, height: size);
      img.fill(canvas, color: img.ColorRgb8(255, 255, 255));
      for (var r = 0; r < qrImg.moduleCount; r++) {
        for (var c = 0; c < qrImg.moduleCount; c++) {
          if (qrImg.isDark(r, c)) {
            img.fillRect(
              canvas,
              x1: (c + quiet) * scale,
              y1: (r + quiet) * scale,
              x2: (c + quiet + 1) * scale - 1,
              y2: (r + quiet + 1) * scale - 1,
              color: img.ColorRgb8(0, 0, 0),
            );
          }
        }
      }

      final pngBytes = Uint8List.fromList(img.encodePng(canvas));
      expect(QrDecoderService.decodeBytes(pngBytes), expected);

      // Test inverted (white QR on dark background).
      final inverted = img.invert(canvas.clone());
      final invBytes = Uint8List.fromList(img.encodePng(inverted));
      expect(QrDecoderService.decodeBytes(invBytes), expected);

      // Blank image returns null cleanly.
      final blank = img.Image(width: 64, height: 64);
      img.fill(blank, color: img.ColorRgb8(240, 240, 240));
      expect(QrDecoderService.decodeBytes(Uint8List.fromList(img.encodePng(blank))), isNull);
    });
  });

  group('UdpTunnel end-to-end over NasServer + NasClient', () {
    test('fails over from unreachable LAN TCP to UDP tunnel and transfers multi-chunk files', () async {
      final tempDir = await Directory.systemTemp.createTemp('anylan_udp_');
      final downloadDir = await Directory.systemTemp.createTemp('anylan_udp_dl_');
      final payload = Uint8List.fromList(
        List<int>.generate(96 * 1024, (i) => i % 251),
      );
      await File(p.join(tempDir.path, 'big.bin')).writeAsBytes(payload);

      final server = NasServer();
      final client = NasClient();

      try {
        await server.start(
          RoomConfig(
            port: 0,
            rootPath: tempDir.path,
            roomToken: 'udp-tok',
          ),
        );
        await server.startUdpTunnel(enableStun: false);
        final udpPort = server.udpTunnel.localPort!;

        // Put an unreachable LAN IP + real UDP tunnel endpoint into one invite.
        final invite = NetworkService.buildInviteCode(
          roomToken: 'udp-tok',
          port: 65432,
          lanIpv4: '192.0.2.1', // TEST-NET unreachable
          stunEndpoint: '127.0.0.1:$udpPort',
        );

        final candidates = ParsedShareLink.parseCandidates(invite);
        expect(candidates.last.isUdpTunnel, isTrue);

        final status = await client.connectShortestRoute(candidates);
        expect(status.tokenValid, isTrue);
        expect(client.activeLink?.routeLabel, contains('UDP Punch'));

        final files = await client.listFiles();
        expect(files.any((f) => f.name == 'big.bin'), isTrue);

        final caps = await client.fetchExtensions();
        expect(caps.isEnabled(PocketExtensionId.fileNas), isTrue);

        final outFile = File(p.join(downloadDir.path, 'big.bin'));
        await client.downloadToFile('big.bin', outFile);
        expect(await outFile.readAsBytes(), payload);
      } finally {
        await client.disconnect();
        client.dispose();
        await server.dispose();
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
        if (downloadDir.existsSync()) await downloadDir.delete(recursive: true);
      }
    });
  });
}
