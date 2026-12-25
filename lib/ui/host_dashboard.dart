import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:qr_flutter/qr_flutter.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../core/extension_registry.dart';
import '../core/network_probe.dart';
import '../core/stun_client.dart';
import '../models/room_config.dart';
import '../models/sync_message.dart';
import '../server/file_handler.dart';
import '../server/nas_server.dart';
import '../services/network_service.dart';
import 'settings_sheet.dart';

/// Callback signature allowing tests to stub wake-lock side effects.
typedef WakelockHandler = Future<void> Function(bool enable);

/// Primary Flutter host dashboard for sharing files and managing watch parties.
class HostDashboard extends StatefulWidget {
  const HostDashboard({
    super.key,
    this.server,
    this.networkService,
    this.networkProbe,
    this.wakelockHandler,
  });

  final NasServer? server;
  final NetworkService? networkService;
  final NetworkProbe? networkProbe;
  final WakelockHandler? wakelockHandler;

  @override
  State<HostDashboard> createState() => _HostDashboardState();
}

class _HostDashboardState extends State<HostDashboard> {
  late final NasServer _server;
  late final bool _ownsServer;
  late final NetworkService _networkService;
  late final NetworkProbe _networkProbe;
  late final bool _allowExternalProbes;
  late final WakelockHandler _wakelockHandler;

  late RoomConfig _config;
  NetworkAddresses _addresses = const NetworkAddresses();
  ReachabilityReport? _reachability;
  bool _autoUpnp = true;
  bool _isBusy = false;

  static const Set<String> _videoExtensions = <String>{
    '.mp4',
    '.webm',
    '.mkv',
    '.mov',
    '.m4v',
    '.avi',
    '.ogv',
  };

  @override
  void initState() {
    super.initState();
    _ownsServer = widget.server == null;
    _config = widget.server?.config ?? RoomConfig.initial();
    _server = widget.server ?? NasServer(initialConfig: _config);
    _networkService = widget.networkService ?? NetworkService();
    _allowExternalProbes =
        widget.networkService == null || widget.networkProbe != null;
    _networkProbe =
        widget.networkProbe ?? NetworkProbe(networkService: _networkService);
    _wakelockHandler = widget.wakelockHandler ?? _defaultWakelockHandler;
    _refreshNetworkAddresses();
  }

  @override
  void dispose() {
    if (_ownsServer) {
      unawaited(_networkProbe.releaseUpnp(_reachability?.upnp));
      unawaited(_server.dispose());
    }
    unawaited(_wakelockHandler(false));
    super.dispose();
  }

  static Future<void> _defaultWakelockHandler(bool enable) async {
    try {
      if (enable) {
        await WakelockPlus.enable();
      } else {
        await WakelockPlus.disable();
      }
    } catch (_) {
      // Headless or unsupported environments may not provide wake-lock DBus/channel.
    }
  }

  Future<void> _refreshNetworkAddresses({bool attemptUpnp = false}) async {
    final useLiveTunnelStun =
        _server.isRunning && _server.udpTunnel.isRunning;
    final report = await _networkProbe.probe(
      externalBaseUrl: _config.externalBaseUrl,
      probeStun: _allowExternalProbes && !useLiveTunnelStun,
      attemptUpnp: _allowExternalProbes && attemptUpnp && _autoUpnp,
      serverPort: _server.boundPort ?? _config.port,
    );
    if (!mounted) return;
    final effectiveReport = useLiveTunnelStun
        ? ReachabilityReport(
            addresses: report.addresses,
            stun: _server.udpTunnel.stunResult,
            upnp: report.upnp,
            tier: _server.udpTunnel.stunResult.natType == NatType.fullConeNat ||
                    report.tier == ReachabilityTier.internetDirect
                ? ReachabilityTier.internetDirect
                : report.tier,
          )
        : report;
    setState(() {
      _reachability = effectiveReport;
      _addresses = effectiveReport.addresses;
    });
  }

  Future<void> _pickFolder() async {
    try {
      final uri = await FilePicker.pickDirectory(
        dialogTitle: 'Select folder to share over AnyLAN',
      );
      if (uri == null || !mounted) return;

      final resolvedPath = _resolvePickedDirectoryUri(uri);
      if (resolvedPath == null) {
        _showMessage(
          'Android scoped storage blocked direct folder reading here. Use "Select Files" instead.',
        );
        return;
      }

      final next = _config.copyWith(
        rootPath: resolvedPath,
        selectedFiles: const <String>[],
      );
      await _applyConfigChange(next);
    } catch (e) {
      _showMessage('Folder selection failed: $e');
    }
  }

  Future<void> _pickFiles() async {
    try {
      final files = await FilePicker.pickFiles(
        dialogTitle: 'Select files to share over AnyLAN',
      );
      if (files.isEmpty || !mounted) return;

      final paths = files.map((f) => f.path).whereType<String>().toList();
      if (paths.isEmpty) {
        _showMessage('Selected files could not be resolved to local paths.');
        return;
      }

      final next = _config.copyWith(
        clearRootPath: true,
        selectedFiles: paths,
      );
      await _applyConfigChange(next);
    } catch (e) {
      _showMessage('File selection failed: $e');
    }
  }

  String? _resolvePickedDirectoryUri(Uri uri) {
    if (uri.scheme == 'file') {
      return uri.toFilePath();
    }
    // Best-effort mapping for Android external storage tree URIs (`primary:Folder`).
    if (!kIsWeb && Platform.isAndroid && uri.scheme == 'content') {
      final decoded = Uri.decodeFull(uri.toString());
      final markerIndex = decoded.indexOf('primary:');
      if (markerIndex != -1) {
        final relative = decoded.substring(markerIndex + 'primary:'.length);
        final candidate = p.join('/storage/emulated/0', relative);
        if (Directory(candidate).existsSync()) {
          return candidate;
        }
      }
    }
    return null;
  }

  Future<void> _applyConfigChange(RoomConfig next) async {
    setState(() => _config = next);
    if (_server.isRunning) {
      await _server.updateConfigLive(next);
    }
  }

  Future<void> _toggleServer() async {
    if (_isBusy) return;
    final hasAnyService = _config.hasSharedContent ||
        _server.extensions.isEnabled(PocketExtensionId.supernode) ||
        _server.extensions.bridges.any((b) => b.enabled);
    if (!_server.isRunning && !hasAnyService) {
      _showMessage(
        'Select a folder/files or enable an extension before starting the node.',
      );
      return;
    }

    setState(() => _isBusy = true);
    try {
      if (_server.isRunning) {
        await _networkProbe.releaseUpnp(_reachability?.upnp);
        await _server.stop();
        await _wakelockHandler(false);
        _showMessage('AnyLAN node stopped.');
      } else {
        final boundPort = await _server.start(_config);
        if (_allowExternalProbes) {
          await _server.startUdpTunnel(enableStun: true);
        }
        await _wakelockHandler(true);
        await _refreshNetworkAddresses(attemptUpnp: true);
        _showMessage('AnyLAN listening on port $boundPort.');
      }
    } catch (e) {
      await _wakelockHandler(false);
      _showMessage('Server error: $e');
    } finally {
      if (mounted) {
        setState(() => _isBusy = false);
      }
    }
  }

  Future<void> _toggleSecurity(bool protect) async {
    if (!protect) {
      await _applyConfigChange(_config.copyWith(clearPassword: true));
      _showMessage('Room switched to Open/Anonymous access.');
      return;
    }

    final pin = await _promptForPin();
    if (pin == null || pin.trim().isEmpty || !mounted) return;
    final hash = RoomConfig.hashPassword(pin.trim());
    await _applyConfigChange(_config.copyWith(passwordHash: hash));
    _showMessage('Room is now PIN/password protected.');
  }

  Future<String?> _promptForPin() {
    final controller = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Set Room PIN / Password'),
        content: TextField(
          controller: controller,
          obscureText: true,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'PIN or Password',
            hintText: 'Enter a secret for friends',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (val) => Navigator.of(ctx).pop(val),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  Future<void> _regenerateToken() async {
    final rotated = _config.copyWith(roomToken: RoomConfig.generateToken());
    await _applyConfigChange(rotated);
    _showMessage('Room token regenerated. Previous share links were revoked.');
  }

  Future<void> _openSettings() async {
    final effectivePort = _config.port == 0
        ? (_server.boundPort ?? 8080)
        : _config.port;
    final result = await showModalBottomSheet<SettingsResult>(
      context: context,
      isScrollControlled: true,
      builder: (_) => SettingsSheet(
        config: _config.copyWith(port: effectivePort),
      ),
    );
    if (result == null || !mounted) return;

    final portChanged = result.port != effectivePort;
    final ipv6Changed = result.enableIpv6 != _config.enableIpv6;
    final next = _config.copyWith(
      port: result.port,
      enableIpv6: result.enableIpv6,
      allowControlByAll: result.allowControlByAll,
      externalBaseUrl: result.externalBaseUrl,
      clearExternalBaseUrl: result.externalBaseUrl == null,
    );

    setState(() {
      _config = next;
    });

    if (_server.isRunning && (portChanged || ipv6Changed)) {
      setState(() => _isBusy = true);
      try {
        await _server.start(next);
        _showMessage('Server restarted on port ${next.port}.');
      } catch (e) {
        _showMessage('Failed to rebind port ${next.port}: $e');
      } finally {
        if (mounted) setState(() => _isBusy = false);
      }
    } else if (_server.isRunning) {
      await _server.updateConfigLive(next, kickGuestsOnSecurityChange: false);
    }

    await _refreshNetworkAddresses();
  }

  String _activeShareUrl() {
    final port = _server.boundPort ?? _config.port;
    final stun = _reachability?.stun;
    final upnp = _reachability?.upnp;
    final stunEndpoint = (stun != null && stun.hasPublicEndpoint)
        ? '${stun.publicIp}:${stun.publicPort}'
        : null;

    return NetworkService.buildInviteCode(
      roomToken: _config.roomToken,
      port: port,
      lanIpv4: _addresses.ipv4,
      ipv6: _config.enableIpv6 ? _addresses.ipv6 : null,
      publicIpv4: upnp?.success == true ? upnp?.externalIp ?? stun?.publicIp : null,
      publicPort: upnp?.success == true ? upnp?.externalPort : null,
      stunEndpoint: stunEndpoint,
      externalBaseUrl: _addresses.externalBaseUrl,
    );
  }

  Future<void> _copyToClipboard(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    _showMessage('$label copied to clipboard.');
  }

  Future<void> _pickVideoForWatchParty() async {
    final videos = await _discoverSharedVideos();
    if (!mounted) return;
    if (videos.isEmpty) {
      _showMessage('No playable video files found in current share.');
      return;
    }

    final chosen = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: <Widget>[
            const ListTile(
              title: Text('Load Video for Watch Party'),
              subtitle: Text('Starts synced playback for all connected browsers'),
            ),
            const Divider(height: 1),
            for (final relPath in videos)
              ListTile(
                leading: const Icon(Icons.movie_outlined),
                title: Text(relPath),
                onTap: () => Navigator.of(ctx).pop(relPath),
              ),
          ],
        ),
      ),
    );

    if (chosen != null) {
      _server.syncHub.hostLoad(chosen, autoPlay: true);
    }
  }

  Future<List<String>> _discoverSharedVideos() async {
    final videos = <String>[];
    if (_config.rootPath != null) {
      final root = Directory(_config.rootPath!);
      if (root.existsSync()) {
        try {
          await for (final entity in root.list(recursive: true, followLinks: false)) {
            if (entity is! File) continue;
            final ext = p.extension(entity.path).toLowerCase();
            final mime = FileHandler.resolveMimeType(entity.path);
            if (_videoExtensions.contains(ext) || mime.startsWith('video/')) {
              final rel = p.relative(entity.path, from: root.path);
              videos.add(rel.replaceAll('\\', '/'));
            }
            if (videos.length >= 100) break;
          }
        } catch (_) {
          // Ignore unreadable subdirectories during quick video scan.
        }
      }
    } else {
      for (final filePath in _config.selectedFiles) {
        final ext = p.extension(filePath).toLowerCase();
        final mime = FileHandler.resolveMimeType(filePath);
        if (_videoExtensions.contains(ext) || mime.startsWith('video/')) {
          videos.add(p.basename(filePath));
        }
      }
    }
    videos.sort();
    return videos;
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final isIos = !kIsWeb && Platform.isIOS;
    final running = _server.isRunning;
    final activePort = _server.boundPort ?? _config.port;
    final shareUrl = _activeShareUrl();

    return Scaffold(
      appBar: AppBar(
        title: const Text('AnyLAN Host'),
        actions: <Widget>[
          IconButton(
            onPressed: _refreshNetworkAddresses,
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh Network IPs',
          ),
          IconButton(
            onPressed: _openSettings,
            icon: const Icon(Icons.settings_outlined),
            tooltip: 'Server & Watch Party Settings',
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          _buildServerControlCard(running, activePort),
          const SizedBox(height: 12),
          _buildStorageCard(isIos),
          const SizedBox(height: 12),
          _buildSecurityCard(),
          const SizedBox(height: 12),
          _buildSharingCard(running, shareUrl, activePort),
          if (running) ...<Widget>[
            const SizedBox(height: 12),
            _buildHostRemoteCard(),
          ],
        ],
      ),
    );
  }

  Widget _buildServerControlCard(bool running, int activePort) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Container(
                  width: 12,
                  height: 12,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: running ? Colors.greenAccent : Colors.grey,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    running
                        ? 'Server Running on port $activePort'
                        : 'Server Stopped',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                ValueListenableBuilder<int>(
                  valueListenable: _server.syncHub.peerCountNotifier,
                  builder: (_, count, _) {
                    return Chip(
                      avatar: const Icon(Icons.people_outline, size: 18),
                      label: Text('$count viewers'),
                    );
                  },
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (_reachability != null) ...<Widget>[
              Text(
                _reachability!.headline,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 6),
            ],
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('Auto-open Router Port (UPnP)'),
              subtitle: const Text(
                'Expose public path automatically so CGNAT friends can connect in 1 step',
              ),
              value: _autoUpnp,
              onChanged: running
                  ? null
                  : (val) => setState(() => _autoUpnp = val),
            ),
            const SizedBox(height: 8),
            FilledButton.icon(
              onPressed: _isBusy ? null : _toggleServer,
              icon: Icon(running ? Icons.stop_circle_outlined : Icons.play_arrow),
              label: Text(running ? 'Stop Server' : 'Start Server'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStorageCard(bool isIos) {
    final shareSummary = _config.rootPath != null
        ? 'Folder: ${_config.rootPath}'
        : _config.selectedFiles.isNotEmpty
            ? '${_config.selectedFiles.length} file(s) selected'
            : 'No folder or files selected yet';

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              'Shared Media & Files',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 6),
            Text(
              shareSummary,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: <Widget>[
                if (!isIos)
                  FilledButton.tonalIcon(
                    onPressed: _pickFolder,
                    icon: const Icon(Icons.folder_open),
                    label: const Text('Select Folder'),
                  ),
                OutlinedButton.icon(
                  onPressed: _pickFiles,
                  icon: const Icon(Icons.file_present_outlined),
                  label: Text(isIos ? 'Select Files (iOS)' : 'Select Files'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSecurityCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Password-Protected Room'),
              subtitle: Text(
                _config.isProtected
                    ? 'Friends must enter your PIN/password to unlock'
                    : 'Open/Anonymous mode — anyone with the QR link can join',
              ),
              value: _config.isProtected,
              onChanged: _toggleSecurity,
            ),
            const SizedBox(height: 4),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: <Widget>[
                Expanded(
                  child: Text(
                    'Control: ${_config.allowControlByAll ? "Everyone" : "Host Only"}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                TextButton.icon(
                  onPressed: _regenerateToken,
                  icon: const Icon(Icons.key_outlined),
                  label: const Text('Regenerate Token'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSharingCard(bool running, String shareUrl, int activePort) {
    final hasIpv6 = _config.enableIpv6 && _addresses.ipv6 != null;
    final hasUpnp = _reachability?.upnp?.success == true;
    final hasStun = _reachability?.stun.hasPublicEndpoint == true;
    final hasExternal = _addresses.externalBaseUrl != null;

    final packedRoutes = <String>[
      if (_addresses.ipv4 != null) 'LAN ${_addresses.ipv4}:$activePort' else 'Localhost:$activePort',
      if (hasIpv6) 'IPv6',
      if (hasUpnp) 'UPnP Public',
      if (hasStun) 'STUN UDP',
      if (hasExternal) 'Tunnel',
    ];

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                'Share Invite & QR Code',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: <Widget>[
                for (final route in packedRoutes)
                  Chip(
                    visualDensity: VisualDensity.compact,
                    label: Text(route),
                  ),
              ],
            ),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(12),
              ),
              child: QrImageView(
                data: shareUrl,
                version: QrVersions.auto,
                size: 180,
                backgroundColor: Colors.white,
              ),
            ),
            const SizedBox(height: 12),
            SelectableText(
              shareUrl,
              maxLines: 2,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: <Widget>[
                FilledButton.tonalIcon(
                  onPressed: () => _copyToClipboard(shareUrl, 'Invite code'),
                  icon: const Icon(Icons.copy),
                  label: const Text('Copy Invite'),
                ),
                if (running)
                  OutlinedButton.icon(
                    onPressed: () => _copyToClipboard(
                      NetworkService.buildHostPlayerUrl(
                        port: activePort,
                        roomToken: _config.roomToken,
                        hostSecret: _server.syncHub.hostSecret,
                      ),
                      'Host Player URL',
                    ),
                    icon: const Icon(Icons.open_in_browser),
                    label: const Text('Copy Host Player Link'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHostRemoteCard() {
    return ValueListenableBuilder<RoomPlaybackState>(
      valueListenable: _server.syncHub.stateNotifier,
      builder: (_, playbackState, _) {
        final hasVideo = playbackState.currentFile != null;
        return Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: <Widget>[
                    Text(
                      'Host Watch-Party Remote',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    FilledButton.tonalIcon(
                      onPressed: _pickVideoForWatchParty,
                      icon: const Icon(Icons.video_library_outlined),
                      label: const Text('Load Video'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  hasVideo
                      ? 'Active: ${playbackState.currentFile} (${playbackState.isPlaying ? "Playing" : "Paused"})'
                      : 'No video active yet. Load a video here or from a browser.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                if (hasVideo) ...<Widget>[
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    children: <Widget>[
                      IconButton.filledTonal(
                        onPressed: () {
                          final pos = playbackState.projectedPosition();
                          _server.syncHub.hostSeek((pos - 10).clamp(0, double.infinity));
                        },
                        icon: const Icon(Icons.replay_10),
                        tooltip: 'Seek -10s',
                      ),
                      FilledButton.icon(
                        onPressed: () {
                          if (playbackState.isPlaying) {
                            _server.syncHub.hostPause();
                          } else {
                            _server.syncHub.hostPlay();
                          }
                        },
                        icon: Icon(
                          playbackState.isPlaying ? Icons.pause : Icons.play_arrow,
                        ),
                        label: Text(playbackState.isPlaying ? 'Pause All' : 'Play All'),
                      ),
                      IconButton.filledTonal(
                        onPressed: () {
                          final pos = playbackState.projectedPosition();
                          _server.syncHub.hostSeek(pos + 10);
                        },
                        icon: const Icon(Icons.forward_10),
                        tooltip: 'Seek +10s',
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}
