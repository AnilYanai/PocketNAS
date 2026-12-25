import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';

import 'package:pocket_nas/server/file_handler.dart';

void main() {
  late Directory tempRoot;
  late Directory outsideDir;
  late FileHandler handler;
  late File sampleVideo;
  late List<int> sampleBytes;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('pocketnas_root_');
    outsideDir = await Directory.systemTemp.createTemp('pocketnas_outside_');

    // Create sample media and nested directory inside root.
    sampleBytes = List<int>.generate(100, (i) => i);
    sampleVideo = File(p.join(tempRoot.path, 'sample.mp4'));
    await sampleVideo.writeAsBytes(sampleBytes);

    final subDir = Directory(p.join(tempRoot.path, 'movies'));
    await subDir.create();
    await File(p.join(subDir.path, 'clip.mkv')).writeAsBytes(<int>[1, 2, 3, 4]);

    // Sensitive file outside the shared root.
    await File(p.join(outsideDir.path, 'secret.txt')).writeAsString('TOP_SECRET');

    handler = FileHandler(rootPath: tempRoot.path);
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
    if (await outsideDir.exists()) {
      await outsideDir.delete(recursive: true);
    }
  });

  group('Path traversal security', () {
    test('rejects ../../etc/passwd on list, download, and stream with 403', () async {
      for (final path in <String>[
        '../../etc/passwd',
        'movies/../../etc/passwd',
        '/etc/passwd',
        r'..\..\etc\passwd',
        '%2e%2e/%2e%2e/etc/passwd',
        'C:\\Windows\\System32\\drivers\\etc\\hosts',
      ]) {
        final listResp = await handler.handleListFiles(
          Request('GET', Uri.parse('http://localhost/api/files?path=${Uri.encodeQueryComponent(path)}')),
        );
        expect(listResp.statusCode, HttpStatus.forbidden, reason: 'list path=$path');

        final dlResp = await handler.handleDownload(
          Request('GET', Uri.parse('http://localhost/api/download?path=${Uri.encodeQueryComponent(path)}')),
        );
        expect(dlResp.statusCode, HttpStatus.forbidden, reason: 'download path=$path');

        final streamResp = await handler.handleStream(
          Request('GET', Uri.parse('http://localhost/api/stream?path=${Uri.encodeQueryComponent(path)}')),
        );
        expect(streamResp.statusCode, HttpStatus.forbidden, reason: 'stream path=$path');
      }
    });

    test('rejects symlink escaping outside shared root with 403', () async {
      final escapeLink = Link(p.join(tempRoot.path, 'escape.txt'));
      try {
        await escapeLink.create(p.join(outsideDir.path, 'secret.txt'));
      } on FileSystemException {
        // Symlink creation may require elevated privileges on Windows.
        return;
      }

      final resp = await handler.handleDownload(
        Request('GET', Uri.parse('http://localhost/api/download?path=escape.txt')),
      );
      expect(resp.statusCode, HttpStatus.forbidden);
    });
  });

  group('Directory listing and downloads', () {
    test('lists folders first then files with MIME types', () async {
      final resp = await handler.handleListFiles(
        Request('GET', Uri.parse('http://localhost/api/files')),
      );
      expect(resp.statusCode, HttpStatus.ok);

      final items = jsonDecode(await resp.readAsString()) as List<dynamic>;
      expect(items.length, 2);

      final first = items[0] as Map<String, dynamic>;
      expect(first['name'], 'movies');
      expect(first['isDir'], true);
      expect(first['mimeType'], isNull);

      final second = items[1] as Map<String, dynamic>;
      expect(second['name'], 'sample.mp4');
      expect(second['isDir'], false);
      expect(second['size'], 100);
      expect(second['mimeType'], 'video/mp4');
    });

    test('lists nested directory and streams download with attachment header', () async {
      final listResp = await handler.handleListFiles(
        Request('GET', Uri.parse('http://localhost/api/files?path=movies')),
      );
      expect(listResp.statusCode, HttpStatus.ok);
      final items = jsonDecode(await listResp.readAsString()) as List<dynamic>;
      expect(items.single['relativePath'], 'movies/clip.mkv');
      expect(items.single['mimeType'], 'video/x-matroska');

      final dlResp = await handler.handleDownload(
        Request('GET', Uri.parse('http://localhost/api/download?path=movies/clip.mkv')),
      );
      expect(dlResp.statusCode, HttpStatus.ok);
      expect(
        dlResp.headers['content-disposition'],
        contains('attachment; filename="clip.mkv"'),
      );
      expect(dlResp.headers['content-length'], '4');
      final bytes = await dlResp.read().expand((chunk) => chunk).toList();
      expect(bytes, <int>[1, 2, 3, 4]);
    });
  });

  group('206 Partial Content Range streaming', () {
    test('returns exact byte slice for explicit start-end range', () async {
      final resp = await handler.handleStream(
        Request(
          'GET',
          Uri.parse('http://localhost/api/stream?path=sample.mp4'),
          headers: const <String, String>{'range': 'bytes=10-24'},
        ),
      );

      expect(resp.statusCode, HttpStatus.partialContent);
      expect(resp.headers['accept-ranges'], 'bytes');
      expect(resp.headers['content-range'], 'bytes 10-24/100');
      expect(resp.headers['content-length'], '15');
      expect(resp.headers['content-type'], 'video/mp4');

      final body = await resp.read().expand((c) => c).toList();
      expect(body, List<int>.generate(15, (i) => 10 + i));
    });

    test('returns tail slice for open-ended range bytes=90-', () async {
      final resp = await handler.handleStream(
        Request(
          'GET',
          Uri.parse('http://localhost/api/stream?path=sample.mp4'),
          headers: const <String, String>{'range': 'bytes=90-'},
        ),
      );

      expect(resp.statusCode, HttpStatus.partialContent);
      expect(resp.headers['content-range'], 'bytes 90-99/100');
      expect(resp.headers['content-length'], '10');

      final body = await resp.read().expand((c) => c).toList();
      expect(body, List<int>.generate(10, (i) => 90 + i));
    });

    test('clamps end past EOF and handles suffix ranges', () async {
      final clamped = await handler.handleStream(
        Request(
          'GET',
          Uri.parse('http://localhost/api/stream?path=sample.mp4'),
          headers: const <String, String>{'range': 'bytes=95-500'},
        ),
      );
      expect(clamped.statusCode, HttpStatus.partialContent);
      expect(clamped.headers['content-range'], 'bytes 95-99/100');
      expect(clamped.headers['content-length'], '5');

      final suffix = await handler.handleStream(
        Request(
          'GET',
          Uri.parse('http://localhost/api/stream?path=sample.mp4'),
          headers: const <String, String>{'range': 'bytes=-5'},
        ),
      );
      expect(suffix.statusCode, HttpStatus.partialContent);
      expect(suffix.headers['content-range'], 'bytes 95-99/100');
      final body = await suffix.read().expand((c) => c).toList();
      expect(body, <int>[95, 96, 97, 98, 99]);
    });

    test('returns 416 for out-of-bounds or inverted range', () async {
      for (final badRange in <String>['bytes=100-110', 'bytes=50-20', 'bytes=foo']) {
        final resp = await handler.handleStream(
          Request(
            'GET',
            Uri.parse('http://localhost/api/stream?path=sample.mp4'),
            headers: <String, String>{'range': badRange},
          ),
        );
        expect(resp.statusCode, HttpStatus.requestedRangeNotSatisfiable);
        expect(resp.headers['content-range'], 'bytes */100');
      }
    });

    test('returns 200 with full stream and Accept-Ranges when Range header is absent', () async {
      final resp = await handler.handleStream(
        Request('GET', Uri.parse('http://localhost/api/stream?path=sample.mp4')),
      );
      expect(resp.statusCode, HttpStatus.ok);
      expect(resp.headers['accept-ranges'], 'bytes');
      expect(resp.headers['content-length'], '100');
      final body = await resp.read().expand((c) => c).toList();
      expect(body, sampleBytes);
    });
  });

  group('Selected files fallback mode (iOS)', () {
    test('lists and streams explicitly selected files with traversal rejection', () async {
      final selectedHandler = FileHandler(
        selectedFiles: <String>[sampleVideo.path],
      );

      final listResp = await selectedHandler.handleListFiles(
        Request('GET', Uri.parse('http://localhost/api/files')),
      );
      expect(listResp.statusCode, HttpStatus.ok);
      final items = jsonDecode(await listResp.readAsString()) as List<dynamic>;
      expect(items.single['name'], 'sample.mp4');

      final traversalResp = await selectedHandler.handleStream(
        Request('GET', Uri.parse('http://localhost/api/stream?path=../sample.mp4')),
      );
      expect(traversalResp.statusCode, HttpStatus.forbidden);
    });
  });
}
