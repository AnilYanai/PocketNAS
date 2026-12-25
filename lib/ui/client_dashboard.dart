import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../core/extension_registry.dart';
import '../models/file_item.dart';
import '../services/nas_client.dart';
import '../services/qr_decoder_service.dart';
import 'qr_scanner_screen.dart';

/// Optional callback allowing tests or custom platforms to choose a save folder.
typedef DownloadDirectoryPicker = Future<String?> Function();

/// Optional callback allowing tests to supply QR screenshot image bytes.
typedef QrImageBytesPicker = Future<Uint8List?> Function();

/// Flutter guest/client screen for pasting or scanning a share link and accessing extensions.
class ClientDashboard extends StatefulWidget {
  const ClientDashboard({
    super.key,
    this.client,
    this.directoryPicker,
    this.qrImageBytesPicker,
  });

  final NasClient? client;
  final DownloadDirectoryPicker? directoryPicker;
  final QrImageBytesPicker? qrImageBytesPicker;

  @override
  State<ClientDashboard> createState() => _ClientDashboardState();
}

enum _ClientConnectionState {
  disconnected,
  connecting,
  pinRequired,
  connected,
}

class _ClientDashboardState extends State<ClientDashboard> {
  late final NasClient _client;
  late final bool _ownsClient;
  late final DownloadDirectoryPicker _directoryPicker;
  late final QrImageBytesPicker _qrImageBytesPicker;

  final TextEditingController _linkController = TextEditingController();
  final TextEditingController _pinController = TextEditingController();
  final TextEditingController _searchController = TextEditingController();

  _ClientConnectionState _state = _ClientConnectionState.disconnected;
  String? _errorMessage;
  String _currentPath = '';
  List<FileItem> _items = const <FileItem>[];
  String _searchQuery = '';
  bool _isLoadingFiles = false;
  RemoteNodeCapabilities? _capabilities;
  final Map<String, LocalLoopbackBridge> _activeBridges =
      <String, LocalLoopbackBridge>{};

  String? _downloadingPath;
  double? _downloadProgress;

  static const Set<String> _imageExtensions = <String>{
    '.png',
    '.jpg',
    '.jpeg',
    '.gif',
    '.webp',
    '.bmp',
  };

  static const Set<String> _textExtensions = <String>{
    '.txt',
    '.md',
    '.json',
    '.log',
    '.csv',
    '.srt',
    '.vtt',
    '.yaml',
    '.yml',
    '.xml',
  };

  @override
  void initState() {
    super.initState();
    _ownsClient = widget.client == null;
    _client = widget.client ?? NasClient();
    _directoryPicker = widget.directoryPicker ?? _defaultDirectoryPicker;
    _qrImageBytesPicker = widget.qrImageBytesPicker ?? _defaultQrImagePicker;
  }

  @override
  void dispose() {
    unawaited(_closeAllBridges());
    _linkController.dispose();
    _pinController.dispose();
    _searchController.dispose();
    if (_ownsClient) {
      _client.dispose();
    }
    super.dispose();
  }

  Future<void> _closeAllBridges() async {
    final open = _activeBridges.values.toList();
    _activeBridges.clear();
    for (final bridge in open) {
      await bridge.close();
    }
  }

  static Future<String?> _defaultDirectoryPicker() async {
    final uri = await FilePicker.pickDirectory(
      dialogTitle: 'Select folder to save downloaded file',
    );
    if (uri == null) return null;
    if (uri.scheme == 'file') {
      return uri.toFilePath();
    }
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

  static Future<Uint8List?> _defaultQrImagePicker() async {
    final picked = await FilePicker.pickFile(
      dialogTitle: 'Select QR code screenshot or image',
      type: FileType.image,
    );
    if (picked?.path != null) {
      return File(picked!.path!).readAsBytes();
    }
    return null;
  }

  Future<void> _pasteFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) {
      _showMessage('Clipboard is empty.');
      return;
    }
    setState(() {
      _linkController.text = text;
      _errorMessage = null;
    });
  }

  Future<void> _scanQrWithCamera() async {
    if (!QrScannerScreen.isCameraSupported) {
      _showMessage(
        'Live camera QR scanner is for mobile/macOS. Use "Upload QR Image" here.',
      );
      return;
    }
    final scanned = await Navigator.of(context).push<String>(
      MaterialPageRoute<String>(
        builder: (_) => const QrScannerScreen(),
      ),
    );
    if (scanned == null || scanned.trim().isEmpty || !mounted) return;
    setState(() {
      _linkController.text = scanned.trim();
      _errorMessage = null;
    });
    await _connect();
  }

  Future<void> _uploadQrImage() async {
    try {
      final bytes = await _qrImageBytesPicker();
      if (bytes == null || !mounted) return;

      final decoded = QrDecoderService.decodeBytes(bytes);
      if (decoded == null || decoded.trim().isEmpty) {
        setState(() {
          _errorMessage = 'No readable QR code found in that image.';
        });
        return;
      }

      setState(() {
        _linkController.text = decoded.trim();
        _errorMessage = null;
      });
      await _connect();
    } catch (e) {
      if (!mounted) return;
      _showMessage('Could not read QR image: $e');
    }
  }

  Future<void> _connect() async {
    FocusScope.of(context).unfocus();
    setState(() {
      _errorMessage = null;
      _state = _ClientConnectionState.connecting;
    });

    try {
      final candidates = ParsedShareLink.parseCandidates(_linkController.text);
      final status = await _client.connectShortestRoute(candidates);
      if (!mounted) return;

      if (!status.tokenValid) {
        await _client.disconnect();
        if (!mounted) return;
        setState(() {
          _state = _ClientConnectionState.disconnected;
          _errorMessage = 'Invalid or expired room token in link.';
        });
        return;
      }

      if (status.isProtected && !status.authenticated) {
        setState(() {
          _state = _ClientConnectionState.pinRequired;
          _pinController.clear();
        });
        return;
      }

      await _enterConnectedMode();
    } on FormatException catch (e) {
      if (!mounted) return;
      setState(() {
        _state = _ClientConnectionState.disconnected;
        _errorMessage = e.message;
      });
    } on NasClientException catch (e) {
      if (!mounted) return;
      setState(() {
        _state = _ClientConnectionState.disconnected;
        _errorMessage = e.message;
      });
    }
  }

  Future<void> _unlockWithPin() async {
    final pin = _pinController.text;
    if (pin.isEmpty) {
      setState(() => _errorMessage = 'Enter the room PIN or password.');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _errorMessage = null;
      _state = _ClientConnectionState.connecting;
    });

    try {
      await _client.login(pin);
      if (!mounted) return;
      await _enterConnectedMode();
    } on NasClientException catch (e) {
      if (!mounted) return;
      setState(() {
        _state = _ClientConnectionState.pinRequired;
        _errorMessage = e.message;
      });
    }
  }

  Future<void> _enterConnectedMode() async {
    setState(() {
      _state = _ClientConnectionState.connected;
      _currentPath = '';
      _searchQuery = '';
      _searchController.clear();
    });
    await _loadCapabilities();
    if (!mounted) return;
    if (_capabilities == null ||
        _capabilities!.isEnabled(PocketExtensionId.fileNas)) {
      await _loadDirectory('');
    }
  }

  Future<void> _loadCapabilities() async {
    try {
      final caps = await _client.fetchExtensions();
      if (!mounted) return;
      setState(() => _capabilities = caps);
    } catch (_) {
      // Fall back gracefully when remote endpoint omits /api/extensions.
      if (!mounted) return;
      setState(() => _capabilities = null);
    }
  }

  Future<void> _toggleBridgeTunnel(PortBridgeRule rule) async {
    final existing = _activeBridges[rule.id];
    if (existing != null) {
      await existing.close();
      if (!mounted) return;
      setState(() => _activeBridges.remove(rule.id));
      _showMessage('Closed local bridge for ${rule.name}.');
      return;
    }
    try {
      final bridge = await _client.openLoopbackBridge(rule);
      if (!mounted) {
        await bridge.close();
        return;
      }
      setState(() => _activeBridges[rule.id] = bridge);
      _showMessage('Listening locally at ${bridge.localUrl}');
    } catch (e) {
      _showMessage('Failed to open local tunnel: $e');
    }
  }

  Future<void> _disconnect() async {
    await _closeAllBridges();
    await _client.disconnect();
    if (!mounted) return;
    setState(() {
      _state = _ClientConnectionState.disconnected;
      _items = const <FileItem>[];
      _capabilities = null;
      _currentPath = '';
      _errorMessage = null;
      _downloadingPath = null;
      _downloadProgress = null;
    });
  }

  Future<void> _loadDirectory(String path) async {
    setState(() {
      _isLoadingFiles = true;
      _errorMessage = null;
    });
    try {
      final items = await _client.listFiles(path: path);
      if (!mounted) return;
      setState(() {
        _currentPath = path;
        _items = items;
        _isLoadingFiles = false;
      });
    } on NasClientException catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoadingFiles = false;
        _errorMessage = e.message;
        if (e.statusCode == HttpStatus.unauthorized) {
          _state = _ClientConnectionState.pinRequired;
        }
      });
    }
  }

  Future<void> _navigateUp() async {
    if (_currentPath.isEmpty) return;
    final parts = _currentPath.split('/')..removeLast();
    await _loadDirectory(parts.join('/'));
  }

  Future<void> _downloadFile(FileItem item) async {
    if (_downloadingPath != null) {
      _showMessage('Wait for the current download to finish.');
      return;
    }

    try {
      final isIos = !kIsWeb && Platform.isIOS;
      final chosenDir = isIos ? null : await _directoryPicker();

      if (!mounted) return;

      if (chosenDir != null) {
        final safeName = p.basename(item.name);
        final targetFile = File(p.join(chosenDir, safeName));
        setState(() {
          _downloadingPath = item.relativePath;
          _downloadProgress = 0;
        });

        await _client.downloadToFile(
          item.relativePath,
          targetFile,
          onProgress: (received, total) {
            if (!mounted) return;
            setState(() {
              _downloadProgress =
                  (total != null && total > 0) ? received / total : null;
            });
          },
        );
        if (!mounted) return;
        _showMessage('Saved to ${targetFile.path}');
      } else if (isIos || widget.directoryPicker == null) {
        // Fallback to native Save/Share sheet on iOS or scoped storage when
        // directory picking isn't supported.
        if (!isIos) {
          // User canceled directory picker on desktop/Android.
          return;
        }
        setState(() {
          _downloadingPath = item.relativePath;
          _downloadProgress = 0;
        });
        final bytes = await _client.downloadToBytes(
          item.relativePath,
          onProgress: (received, total) {
            if (!mounted) return;
            setState(() {
              _downloadProgress =
                  (total != null && total > 0) ? received / total : null;
            });
          },
        );
        if (!mounted) return;
        await FilePicker.saveFile(
          fileName: p.basename(item.name),
          bytes: bytes,
          mimeType: item.mimeType ?? 'application/octet-stream',
          dialogTitle: 'Save ${item.name}',
        );
        if (!mounted) return;
        _showMessage('Downloaded ${item.name}.');
      }
    } on NasClientException catch (e) {
      if (!mounted) return;
      _showMessage(e.message);
    } catch (e) {
      if (!mounted) return;
      _showMessage('Download failed: $e');
    } finally {
      if (mounted) {
        setState(() {
          _downloadingPath = null;
          _downloadProgress = null;
        });
      }
    }
  }

  Future<void> _copyFileLink(FileItem item) async {
    final isVideo = (item.mimeType ?? '').startsWith('video/');
    final url = _client.buildFileUrl(item.relativePath, stream: isVideo);
    await Clipboard.setData(ClipboardData(text: url.toString()));
    _showMessage('Direct link for ${item.name} copied.');
  }

  bool _canPreview(FileItem item) {
    if (item.isDir) return false;
    final ext = p.extension(item.name).toLowerCase();
    final mime = item.mimeType ?? '';
    return _imageExtensions.contains(ext) ||
        mime.startsWith('image/') ||
        _textExtensions.contains(ext) ||
        mime.startsWith('text/');
  }

  Future<void> _previewFile(FileItem item) async {
    final ext = p.extension(item.name).toLowerCase();
    final mime = item.mimeType ?? '';
    final isImage = _imageExtensions.contains(ext) || mime.startsWith('image/');

    if (isImage) {
      final imageUrl = _client.buildFileUrl(item.relativePath).toString();
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(item.name),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520, maxHeight: 420),
            child: InteractiveViewer(
              child: Image.network(
                imageUrl,
                fit: BoxFit.contain,
                errorBuilder: (_, _, _) =>
                    const Text('Could not render image preview.'),
              ),
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Close'),
            ),
          ],
        ),
      );
      return;
    }

    try {
      final text = await _client.fetchTextPreview(item.relativePath);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(item.name),
          content: SizedBox(
            width: 520,
            child: SingleChildScrollView(
              child: SelectableText(
                text,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
              ),
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Close'),
            ),
          ],
        ),
      );
    } on NasClientException catch (e) {
      _showMessage(e.message);
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  List<FileItem> get _filteredItems {
    if (_searchQuery.isEmpty) return _items;
    final needle = _searchQuery.toLowerCase();
    return _items
        .where((item) => item.name.toLowerCase().contains(needle))
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('AnyLAN Client'),
        actions: <Widget>[
          if (_state == _ClientConnectionState.connected)
            IconButton(
              onPressed: _isLoadingFiles
                  ? null
                  : () => _loadDirectory(_currentPath),
              icon: const Icon(Icons.refresh),
              tooltip: 'Refresh Files',
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          _buildConnectionCard(),
          if (_state == _ClientConnectionState.pinRequired) ...<Widget>[
            const SizedBox(height: 12),
            _buildPinCard(),
          ],
          if (_state == _ClientConnectionState.connected) ...<Widget>[
            if (_capabilities != null &&
                _capabilities!.bridges.isNotEmpty) ...<Widget>[
              const SizedBox(height: 12),
              _buildRemoteBridgesCard(),
            ],
            if (_capabilities == null ||
                _capabilities!.isEnabled(PocketExtensionId.fileNas)) ...<Widget>[
              const SizedBox(height: 12),
              _buildExplorerCard(),
            ] else ...<Widget>[
              const SizedBox(height: 12),
              const Card(
                child: Padding(
                  padding: EdgeInsets.all(16),
                  child: Text(
                    'File NAS extension is disabled on this host.',
                  ),
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildRemoteBridgesCard() {
    final bridges = _capabilities?.bridges ?? const <PortBridgeRule>[];
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              'Host Port Bridges',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 4),
            Text(
              'Map a bridged service on the host to your local 127.0.0.1 port.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            for (final rule in bridges)
              Builder(
                builder: (context) {
                  final active = _activeBridges[rule.id];
                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      active != null ? Icons.link : Icons.lan_outlined,
                      color: active != null ? Colors.greenAccent : null,
                    ),
                    title: Text(rule.name),
                    subtitle: Text(
                      active != null
                          ? 'Active at ${active.localUrl} -> Host:${rule.targetPort}'
                          : 'Host local port ${rule.targetPort}',
                    ),
                    trailing: Wrap(
                      spacing: 4,
                      children: <Widget>[
                        if (active != null)
                          IconButton(
                            onPressed: () async {
                              await Clipboard.setData(
                                ClipboardData(text: active.localUrl),
                              );
                              _showMessage('Copied ${active.localUrl}');
                            },
                            icon: const Icon(Icons.copy),
                            tooltip: 'Copy Local URL',
                          ),
                        FilledButton.tonal(
                          onPressed: () => _toggleBridgeTunnel(rule),
                          child: Text(active != null ? 'Close' : 'Open Tunnel'),
                        ),
                      ],
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildConnectionCard() {
    final isConnecting = _state == _ClientConnectionState.connecting;
    final isConnectedOrPin =
        _state == _ClientConnectionState.connected ||
        _state == _ClientConnectionState.pinRequired;

    final (statusColor, statusLabel) = switch (_state) {
      _ClientConnectionState.disconnected => (Colors.grey, 'Disconnected'),
      _ClientConnectionState.connecting => (Colors.amber, 'Connecting...'),
      _ClientConnectionState.pinRequired => (
          Colors.orangeAccent,
          'PIN Required',
        ),
      _ClientConnectionState.connected => (
          Colors.greenAccent,
          'Connected (${_client.activeLink?.routeLabel ?? "Direct"}: ${_client.activeLink?.baseUri.host ?? "Host"})',
        ),
    };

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
                    color: statusColor,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    statusLabel,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                if (isConnectedOrPin)
                  TextButton.icon(
                    onPressed: _disconnect,
                    icon: const Icon(Icons.link_off),
                    label: const Text('Disconnect'),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _linkController,
              enabled: !isConnecting && _state != _ClientConnectionState.connected,
              keyboardType: TextInputType.url,
              decoration: InputDecoration(
                labelText: 'Guest Share Link',
                hintText: 'anylan://... or http://192.168.1.2:8080/?token=...',
                border: const OutlineInputBorder(),
                suffixIcon: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    IconButton(
                      onPressed: isConnecting ||
                              _state == _ClientConnectionState.connected
                          ? null
                          : _pasteFromClipboard,
                      icon: const Icon(Icons.content_paste),
                      tooltip: 'Paste Link',
                    ),
                    if (_linkController.text.isNotEmpty &&
                        _state != _ClientConnectionState.connected)
                      IconButton(
                        onPressed: () => setState(() {
                          _linkController.clear();
                          _errorMessage = null;
                        }),
                        icon: const Icon(Icons.clear),
                        tooltip: 'Clear',
                      ),
                  ],
                ),
              ),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _connect(),
            ),
            if (_errorMessage != null) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                _errorMessage!,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ],
            if (_state != _ClientConnectionState.connected) ...<Widget>[
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  FilledButton.icon(
                    onPressed: isConnecting ? null : _connect,
                    icon: const Icon(Icons.login),
                    label: Text(isConnecting ? 'Connecting...' : 'Connect'),
                  ),
                  if (QrScannerScreen.isCameraSupported)
                    FilledButton.tonalIcon(
                      onPressed: isConnecting ? null : _scanQrWithCamera,
                      icon: const Icon(Icons.qr_code_scanner),
                      label: const Text('Scan QR'),
                    ),
                  OutlinedButton.icon(
                    onPressed: isConnecting ? null : _uploadQrImage,
                    icon: const Icon(Icons.add_photo_alternate_outlined),
                    label: const Text('Upload QR Image'),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildPinCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              'Password-Protected Room',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 6),
            Text(
              'Enter the PIN or password shared by the host to browse files.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _pinController,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'Room PIN / Password',
                border: OutlineInputBorder(),
              ),
              onSubmitted: (_) => _unlockWithPin(),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _unlockWithPin,
              icon: const Icon(Icons.lock_open),
              label: const Text('Unlock Room'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildExplorerCard() {
    final visible = _filteredItems;
    final segments = _currentPath.isEmpty
        ? const <String>[]
        : _currentPath.split('/');

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                if (_currentPath.isNotEmpty)
                  IconButton(
                    onPressed: _isLoadingFiles ? null : _navigateUp,
                    icon: const Icon(Icons.arrow_upward),
                    tooltip: 'Parent Folder',
                  ),
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: <Widget>[
                        ActionChip(
                          label: const Text('Root'),
                          onPressed: _currentPath.isEmpty
                              ? null
                              : () => _loadDirectory(''),
                        ),
                        for (var i = 0; i < segments.length; i++) ...<Widget>[
                          const Padding(
                            padding: EdgeInsets.symmetric(horizontal: 4),
                            child: Icon(Icons.chevron_right, size: 16),
                          ),
                          ActionChip(
                            label: Text(segments[i]),
                            onPressed: i == segments.length - 1
                                ? null
                                : () => _loadDirectory(
                                      segments.sublist(0, i + 1).join('/'),
                                    ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _searchController,
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search),
                hintText: 'Filter files in this folder',
                border: const OutlineInputBorder(),
                isDense: true,
                suffixIcon: _searchQuery.isNotEmpty
                    ? IconButton(
                        onPressed: () => setState(() {
                          _searchController.clear();
                          _searchQuery = '';
                        }),
                        icon: const Icon(Icons.clear),
                      )
                    : null,
              ),
              onChanged: (val) => setState(() => _searchQuery = val.trim()),
            ),
            if (_downloadingPath != null) ...<Widget>[
              const SizedBox(height: 12),
              LinearProgressIndicator(value: _downloadProgress),
              const SizedBox(height: 4),
              Text(
                _downloadProgress != null
                    ? 'Downloading ${p.basename(_downloadingPath!)} (${(_downloadProgress! * 100).round()}%)'
                    : 'Downloading ${p.basename(_downloadingPath!)}...',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            const SizedBox(height: 12),
            if (_isLoadingFiles)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (visible.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Center(
                  child: Text(
                    _items.isEmpty
                        ? 'This shared folder is empty.'
                        : 'No files match "$_searchQuery".',
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                ),
              )
            else
              ListView.separated(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                itemCount: visible.length,
                separatorBuilder: (_, _) => const Divider(height: 1),
                itemBuilder: (context, index) => _buildFileTile(visible[index]),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildFileTile(FileItem item) {
    final icon = _iconForItem(item);
    final subtitle = item.isDir
        ? 'Folder'
        : '${_formatBytes(item.size)}${item.mimeType != null ? ' • ${item.mimeType}' : ''}';

    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(icon),
      title: Text(item.name),
      subtitle: Text(subtitle),
      onTap: item.isDir
          ? () => _loadDirectory(item.relativePath)
          : (_canPreview(item) ? () => _previewFile(item) : null),
      trailing: item.isDir
          ? const Icon(Icons.chevron_right)
          : Wrap(
              spacing: 4,
              children: <Widget>[
                if (_canPreview(item))
                  IconButton(
                    onPressed: () => _previewFile(item),
                    icon: const Icon(Icons.visibility_outlined),
                    tooltip: 'Preview',
                  ),
                IconButton(
                  onPressed: () => _copyFileLink(item),
                  icon: const Icon(Icons.link),
                  tooltip: 'Copy Direct Link',
                ),
                IconButton(
                  onPressed: () => _downloadFile(item),
                  icon: const Icon(Icons.download_outlined),
                  tooltip: 'Download',
                ),
              ],
            ),
    );
  }

  static IconData _iconForItem(FileItem item) {
    if (item.isDir) return Icons.folder_outlined;
    final mime = item.mimeType ?? '';
    if (mime.startsWith('video/')) return Icons.movie_outlined;
    if (mime.startsWith('audio/')) return Icons.audiotrack_outlined;
    if (mime.startsWith('image/')) return Icons.image_outlined;
    if (mime.startsWith('text/')) return Icons.description_outlined;
    return Icons.insert_drive_file_outlined;
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    const units = <String>['KB', 'MB', 'GB', 'TB'];
    var value = bytes.toDouble();
    var unitIndex = -1;
    while (value >= 1024 && unitIndex < units.length - 1) {
      value /= 1024;
      unitIndex++;
    }
    return '${value.toStringAsFixed(value >= 10 ? 1 : 2)} ${units[unitIndex]}';
  }
}
