import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:pocket_nas/models/room_config.dart';
import 'package:pocket_nas/server/nas_server.dart';
import 'package:pocket_nas/services/nas_client.dart';

void main() {
  group('ParsedShareLink.parse', () {
    test('parses IPv4, IPv6, external tunnel URLs, and bare host:port', () {
      final ipv4 = ParsedShareLink.parse('http://192.168.1.2:8080/?token=abc123');
      expect(ipv4.baseUri.toString(), 'http://192.168.1.2:8080');
      expect(ipv4.roomToken, 'abc123');

      final ipv6 = ParsedShareLink.parse('http://[2001:db8::1]:8080/?token=v6tok');
      expect(ipv6.baseUri.host, '2001:db8::1');
      expect(ipv6.baseUri.port, 8080);
      expect(ipv6.roomToken, 'v6tok');

      final tunnel = ParsedShareLink.parse(
        'https://my-nas.trycloudflare.com/?token=ext-tok',
      );
      expect(tunnel.baseUri.toString(), 'https://my-nas.trycloudflare.com');
      expect(tunnel.roomToken, 'ext-tok');

      final bare = ParsedShareLink.parse('192.168.1.50:9000', overrideToken: 't1');
      expect(bare.baseUri.toString(), 'http://192.168.1.50:9000');
      expect(bare.roomToken, 't1');

      expect(() => ParsedShareLink.parse('   '), throwsFormatException);
      expect(() => ParsedShareLink.parse('ftp://1.2.3.4'), throwsFormatException);
    });
  });

  group('NasClient + NasServer integration', () {
    late Directory tempRoot;
    late Directory downloadDir;
    late NasServer server;
    late NasClient client;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('pocketnas_srv_');
      downloadDir = await Directory.systemTemp.createTemp('pocketnas_dl_');

      await File(p.join(tempRoot.path, 'notes.txt')).writeAsString('hello nas');
      final sub = Directory(p.join(tempRoot.path, 'docs'));
      await sub.create();
      await File(p.join(sub.path, 'readme.md')).writeAsString('# PocketNAS');

      server = NasServer();
      client = NasClient();
    });

    tearDown(() async {
      client.dispose();
      await server.dispose();
      if (tempRoot.existsSync()) await tempRoot.delete(recursive: true);
      if (downloadDir.existsSync()) await downloadDir.delete(recursive: true);
    });

    test('connects in Open mode, browses subfolders, and downloads file', () async {
      final port = await server.start(
        RoomConfig(
          port: 0,
          rootPath: tempRoot.path,
          roomToken: 'open-token',
        ),
      );

      final badLink = ParsedShareLink.parse(
        'http://127.0.0.1:$port/?token=wrong-token',
      );
      final badStatus = await client.connect(badLink);
      expect(badStatus.tokenValid, isFalse);

      final goodLink = ParsedShareLink.parse(
        'http://127.0.0.1:$port/?token=open-token',
      );
      final status = await client.connect(goodLink);
      expect(status.tokenValid, isTrue);
      expect(status.isProtected, isFalse);
      expect(status.authenticated, isTrue);

      final rootItems = await client.listFiles();
      expect(rootItems.map((e) => e.name), containsAll(<String>['docs', 'notes.txt']));

      final subItems = await client.listFiles(path: 'docs');
      expect(subItems.length, 1);
      expect(subItems.first.name, 'readme.md');

      final dest = File(p.join(downloadDir.path, 'readme.md'));
      var progressCalls = 0;
      await client.downloadToFile(
        'docs/readme.md',
        dest,
        onProgress: (_, _) => progressCalls++,
      );
      expect(progressCalls, greaterThan(0));
      expect(await dest.readAsString(), '# PocketNAS');
    });

    test('connects in Protected mode, unlocks with PIN, and downloads file', () async {
      final port = await server.start(
        RoomConfig(
          port: 0,
          rootPath: tempRoot.path,
          roomToken: 'sec-token',
          passwordHash: RoomConfig.hashPassword('4321'),
        ),
      );

      final link = ParsedShareLink.parse(
        'http://127.0.0.1:$port/?token=sec-token',
      );
      final status = await client.connect(link);
      expect(status.tokenValid, isTrue);
      expect(status.isProtected, isTrue);
      expect(status.authenticated, isFalse);

      await expectLater(
        client.login('0000'),
        throwsA(isA<NasClientException>()),
      );

      await client.login('4321');
      final items = await client.listFiles();
      expect(items.any((e) => e.name == 'notes.txt'), isTrue);

      final preview = await client.fetchTextPreview('notes.txt');
      expect(preview, 'hello nas');

      await client.disconnect();
      expect(client.isConnected, isFalse);
    });
  });
}
