import 'package:material_ui/material_ui.dart';

import '../models/room_config.dart';

/// Result returned when the host applies changes in [SettingsSheet].
class SettingsResult {
  const SettingsResult({
    required this.port,
    required this.enableIpv6,
    required this.allowControlByAll,
    required this.externalBaseUrl,
  });

  final int port;
  final bool enableIpv6;
  final bool allowControlByAll;
  final String? externalBaseUrl;
}

/// Modal bottom sheet for port, IPv6, playback control, and tunnel URL settings.
class SettingsSheet extends StatefulWidget {
  const SettingsSheet({
    super.key,
    required this.config,
  });

  final RoomConfig config;

  @override
  State<SettingsSheet> createState() => _SettingsSheetState();
}

class _SettingsSheetState extends State<SettingsSheet> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _portController;
  late final TextEditingController _tunnelController;
  late bool _enableIpv6;
  late bool _allowControlByAll;

  @override
  void initState() {
    super.initState();
    _portController = TextEditingController(text: '${widget.config.port}');
    _tunnelController = TextEditingController(
      text: widget.config.externalBaseUrl ?? '',
    );
    _enableIpv6 = widget.config.enableIpv6;
    _allowControlByAll = widget.config.allowControlByAll;
  }

  @override
  void dispose() {
    _portController.dispose();
    _tunnelController.dispose();
    super.dispose();
  }

  void _submit() {
    if (!_formKey.currentState!.validate()) return;
    final port = int.parse(_portController.text.trim());
    final rawTunnel = _tunnelController.text.trim();
    Navigator.of(context).pop(
      SettingsResult(
        port: port,
        enableIpv6: _enableIpv6,
        allowControlByAll: _allowControlByAll,
        externalBaseUrl: rawTunnel.isEmpty ? null : rawTunnel,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(20, 16, 20, 20 + bottomInset),
        child: SingleChildScrollView(
          child: Form(
            key: _formKey,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: <Widget>[
                    Text(
                      'Server & Party Settings',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    IconButton(
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close),
                      tooltip: 'Close',
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _portController,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Server Port',
                    hintText: '8080',
                    helperText: 'Use 1024–65535 on Android/Linux without root',
                    border: OutlineInputBorder(),
                  ),
                  validator: (value) {
                    final parsed = int.tryParse(value?.trim() ?? '');
                    if (parsed == null || parsed < 1024 || parsed > 65535) {
                      return 'Enter a valid port between 1024 and 65535';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 16),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Enable IPv6 Hosting & URL'),
                  subtitle: const Text(
                    'Bind dual-stack IPv6 when supported and display IPv6 share link',
                  ),
                  value: _enableIpv6,
                  onChanged: (val) => setState(() => _enableIpv6 = val),
                ),
                const Divider(height: 24),
                Text(
                  'Watch Party Playback Control',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 8),
                SegmentedButton<bool>(
                  segments: const <ButtonSegment<bool>>[
                    ButtonSegment<bool>(
                      value: false,
                      label: Text('Host Only'),
                      icon: Icon(Icons.shield_outlined),
                    ),
                    ButtonSegment<bool>(
                      value: true,
                      label: Text('Everyone'),
                      icon: Icon(Icons.groups_outlined),
                    ),
                  ],
                  selected: <bool>{_allowControlByAll},
                  onSelectionChanged: (selection) {
                    setState(() => _allowControlByAll = selection.first);
                  },
                ),
                const SizedBox(height: 16),
                TextFormField(
                  controller: _tunnelController,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                    labelText: 'External Tunnel URL (Optional)',
                    hintText: 'https://my-nas.trycloudflare.com',
                    helperText:
                        'Optional Cloudflare Tunnel or Tailscale base URL for Internet sharing',
                    border: OutlineInputBorder(),
                  ),
                  validator: (value) {
                    final trimmed = value?.trim() ?? '';
                    if (trimmed.isEmpty) return null;
                    final uri = Uri.tryParse(trimmed);
                    if (uri == null ||
                        !uri.hasScheme ||
                        (uri.scheme != 'http' && uri.scheme != 'https') ||
                        uri.host.isEmpty) {
                      return 'Enter a valid http:// or https:// base URL';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 20),
                FilledButton.icon(
                  onPressed: _submit,
                  icon: const Icon(Icons.check),
                  label: const Text('Apply Settings'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
