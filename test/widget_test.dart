import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:qr_flutter/qr_flutter.dart';

import 'package:pocket_nas/models/file_item.dart';
import 'package:pocket_nas/models/room_config.dart';
import 'package:pocket_nas/server/nas_server.dart';
import 'package:pocket_nas/services/nas_client.dart';
import 'package:pocket_nas/services/network_service.dart';
import 'package:pocket_nas/ui/client_dashboard.dart';
import 'package:pocket_nas/ui/home_shell.dart';
import 'package:pocket_nas/ui/host_dashboard.dart';

class _FakeNetworkService extends NetworkService {
  @override
  Future<NetworkAddresses> detectAddresses({String? externalBaseUrl}) async {
    return NetworkAddresses(
      ipv4: '192.168.1.50',
      ipv6: '2001:db8::50',
      externalBaseUrl: externalBaseUrl,
    );
  }
}

class _FakeNasServer extends NasServer {
  _FakeNasServer({super.initialConfig});

  bool _running = false;
  int? _port;
  RoomConfig? _overrideConfig;

  @override
  RoomConfig get config => _overrideConfig ?? super.config;

  @override
  bool get isRunning => _running;

  @override
  int? get boundPort => _port;

  @override
  Future<int> start(RoomConfig config) async {
    _overrideConfig = config;
    _running = true;
    _port = config.port == 0 ? 8080 : config.port;
    await super.updateConfigLive(config, kickGuestsOnSecurityChange: false);
    return _port!;
  }

  @override
  Future<void> stop() async {
    _running = false;
    _port = null;
  }

  @override
  Future<void> updateConfigLive(
    RoomConfig next, {
    bool kickGuestsOnSecurityChange = true,
  }) async {
    _overrideConfig = next;
    await super.updateConfigLive(
      next,
      kickGuestsOnSecurityChange: kickGuestsOnSecurityChange,
    );
  }
}

class _FakeNasClient extends NasClient {
  ParsedShareLink? _link;
  bool _unlocked = false;
  bool requirePin = true;

  @override
  ParsedShareLink? get activeLink => _link;

  @override
  bool get isConnected => _link != null;

  @override
  Future<RoomAuthStatus> connect(ParsedShareLink link) async {
    _link = link;
    _unlocked = !requirePin;
    return RoomAuthStatus(
      tokenValid: link.roomToken == 'ui-tok',
      isProtected: requirePin,
      authenticated: _unlocked,
    );
  }

  @override
  Future<void> login(String password) async {
    if (password != '1234') {
      throw const NasClientException('Incorrect PIN or password');
    }
    _unlocked = true;
  }

  @override
  Future<List<FileItem>> listFiles({String path = ''}) async {
    if (path == 'docs') {
      return const <FileItem>[
        FileItem(
          name: 'guide.txt',
          relativePath: 'docs/guide.txt',
          isDir: false,
          size: 10,
          mimeType: 'text/plain',
        ),
      ];
    }
    return const <FileItem>[
      FileItem(
        name: 'docs',
        relativePath: 'docs',
        isDir: true,
        size: 0,
      ),
      FileItem(
        name: 'sample.txt',
        relativePath: 'sample.txt',
        isDir: false,
        size: 10,
        mimeType: 'text/plain',
      ),
    ];
  }

  @override
  Future<void> downloadToFile(
    String relativePath,
    File destination, {
    DownloadProgressCallback? onProgress,
  }) async {
    destination.parent.createSync(recursive: true);
    destination.writeAsStringSync('ui payload');
    onProgress?.call(10, 10);
  }

  @override
  Future<void> disconnect() async {
    _link = null;
    _unlocked = false;
  }
}

void main() {
  testWidgets('Bundled assets/web files load from Flutter rootBundle', (
    WidgetTester tester,
  ) async {
    final html = await rootBundle.loadString('assets/web/index.html');
    final css = await rootBundle.loadString('assets/web/styles.css');
    final js = await rootBundle.loadString('assets/web/app.js');

    expect(html, contains('PocketNAS'));
    expect(css, contains('--bg:'));
    expect(js, contains('DRIFT_THRESHOLD_SECONDS'));
  });

  testWidgets('HostDashboard starts/stops server, toggles wake lock, and updates settings', (
    WidgetTester tester,
  ) async {
    final wakelockEvents = <bool>[];
    final server = _FakeNasServer(
      initialConfig: RoomConfig(
        port: 8080,
        rootPath: '/tmp/shared-media',
        roomToken: 'test-token',
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: HostDashboard(
          server: server,
          networkService: _FakeNetworkService(),
          wakelockHandler: (enabled) async => wakelockEvents.add(enabled),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('AnyLAN Host'), findsOneWidget);
    expect(find.text('Server Stopped'), findsOneWidget);
    expect(find.text('Start Server'), findsOneWidget);
    expect(find.text('Password-Protected Room'), findsOneWidget);
    expect(find.text('0 viewers'), findsOneWidget);

    // Start server -> enables wake lock and exposes Stop Server + Host Remote.
    await tester.tap(find.text('Start Server'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(server.isRunning, isTrue);
    expect(find.text('Stop Server'), findsOneWidget);
    expect(wakelockEvents, <bool>[true]);

    // Scroll down the ListView to verify the Host Watch-Party Remote card renders.
    await tester.scrollUntilVisible(
      find.text('Host Watch-Party Remote'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Host Watch-Party Remote'), findsOneWidget);

    // Open SettingsSheet (AppBar button is pinned) and toggle Everyone Can Control.
    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pumpAndSettle();
    expect(find.text('Server & Party Settings'), findsOneWidget);
    await tester.tap(find.text('Everyone'));
    await tester.ensureVisible(find.text('Apply Settings'));
    await tester.tap(find.text('Apply Settings'));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('Control: Everyone'),
      -200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Control: Everyone'), findsOneWidget);

    // Scroll back up to Stop Server -> disables wake lock cleanly.
    await tester.scrollUntilVisible(
      find.text('Stop Server'),
      -200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Stop Server'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(server.isRunning, isFalse);
    expect(wakelockEvents, <bool>[true, false]);

    await server.dispose();
  });

  testWidgets('HomeShell switches between Host and Client tabs preserving host state', (
    WidgetTester tester,
  ) async {
    final server = _FakeNasServer(
      initialConfig: RoomConfig(
        port: 8080,
        rootPath: '/tmp/shared-media',
        roomToken: 'test-token',
      ),
    );
    final client = NasClient();

    await tester.pumpWidget(
      MaterialApp(
        home: HomeShell(
          server: server,
          networkService: _FakeNetworkService(),
          wakelockHandler: (_) async {},
          client: client,
        ),
      ),
    );
    await tester.pump();

    expect(find.text('AnyLAN Host'), findsOneWidget);
    await tester.tap(find.text('Start Server'));
    await tester.pump();
    expect(server.isRunning, isTrue);

    // Switch to Client tab.
    await tester.tap(find.text('Client'));
    await tester.pump();
    expect(find.text('AnyLAN Client'), findsOneWidget);
    expect(find.text('Guest Share Link'), findsOneWidget);

    // Switch to Extensions tab.
    await tester.tap(find.text('Extensions'));
    await tester.pump();
    expect(find.text('AnyLAN Extensions'), findsOneWidget);
    expect(find.text('PocketNAS'), findsOneWidget);

    // Switch back to Host tab and verify server remained running.
    await tester.tap(find.text('Host'));
    await tester.pump();
    expect(find.text('Stop Server'), findsOneWidget);
    expect(server.isRunning, isTrue);

    client.dispose();
    await server.dispose();
  });

  testWidgets('ClientDashboard connects via share link, unlocks PIN, browses, and downloads', (
    WidgetTester tester,
  ) async {
    final downloadDir = Directory.systemTemp.createTempSync('pocketnas_ui_dl_');
    final client = _FakeNasClient();

    try {
      await tester.pumpWidget(
        MaterialApp(
          home: ClientDashboard(
            client: client,
            directoryPicker: () async => downloadDir.path,
          ),
        ),
      );
      await tester.pump();

      await tester.enterText(
        find.byType(TextField).first,
        'http://127.0.0.1:8080/?token=ui-tok',
      );
      await tester.pump();

      await tester.tap(find.text('Connect'));
      await tester.pumpAndSettle();

      // Protected room prompts for PIN first.
      expect(find.text('Password-Protected Room'), findsOneWidget);
      await tester.enterText(find.byType(TextField).last, '1234');
      await tester.tap(find.text('Unlock Room'));
      await tester.pumpAndSettle();

      // Root items listed.
      expect(find.text('docs'), findsOneWidget);
      expect(find.text('sample.txt'), findsOneWidget);

      // Navigate into subfolder and back via Root chip.
      await tester.tap(find.text('docs'));
      await tester.pumpAndSettle();
      expect(find.text('guide.txt'), findsOneWidget);

      await tester.tap(find.text('Root'));
      await tester.pumpAndSettle();
      expect(find.text('sample.txt'), findsOneWidget);

      // Download sample.txt into temp downloadDir.
      await tester.tap(find.byTooltip('Download'));
      await tester.pumpAndSettle();

      final savedFile = File(p.join(downloadDir.path, 'sample.txt'));
      expect(savedFile.existsSync(), isTrue);
      expect(savedFile.readAsStringSync(), 'ui payload');
    } finally {
      client.dispose();
      if (downloadDir.existsSync()) {
        downloadDir.deleteSync(recursive: true);
      }
    }
  });

  testWidgets('ClientDashboard Upload QR Image decodes screenshot and connects', (
    WidgetTester tester,
  ) async {
    const shareUrl = 'http://127.0.0.1:8080/?token=ui-tok';
    final qr = QrCode.fromData(
      data: shareUrl,
      errorCorrectLevel: QrErrorCorrectLevel.M,
    );
    final qrImg = QrImage(qr);
    const scale = 5;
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

    final client = _FakeNasClient()..requirePin = false;
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: ClientDashboard(
            client: client,
            qrImageBytesPicker: () async => pngBytes,
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('Upload QR Image'));
      await tester.pumpAndSettle();

      expect(find.text('sample.txt'), findsOneWidget);
    } finally {
      client.dispose();
    }
  });
}
