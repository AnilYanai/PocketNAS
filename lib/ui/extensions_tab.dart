import 'package:material_ui/material_ui.dart';

import '../core/extension_registry.dart';
import '../server/nas_server.dart';

/// Base-node extension manager for enabling services and configuring local port bridges.
class ExtensionsTab extends StatefulWidget {
  const ExtensionsTab({
    super.key,
    required this.server,
  });

  final NasServer server;

  @override
  State<ExtensionsTab> createState() => _ExtensionsTabState();
}

class _ExtensionsTabState extends State<ExtensionsTab> {
  ExtensionRegistry get _registry => widget.server.extensions;

  Future<void> _promptAddBridge() async {
    final nameController = TextEditingController();
    final portController = TextEditingController(text: '9090');
    final formKey = GlobalKey<FormState>();

    final rule = await showDialog<PortBridgeRule>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Add Local Port Bridge'),
        content: Form(
          key: formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              TextFormField(
                controller: nameController,
                decoration: const InputDecoration(
                  labelText: 'Service Name',
                  hintText: 'e.g. Broadcast Server',
                  border: OutlineInputBorder(),
                ),
                validator: (val) =>
                    (val == null || val.trim().isEmpty) ? 'Enter a name' : null,
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: portController,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'Local Port on Host (127.0.0.1)',
                  hintText: '9090',
                  border: OutlineInputBorder(),
                ),
                validator: (val) {
                  final parsed = int.tryParse(val?.trim() ?? '');
                  if (parsed == null || parsed < 1 || parsed > 65535) {
                    return 'Enter a valid port (1–65535)';
                  }
                  return null;
                },
              ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              if (!formKey.currentState!.validate()) return;
              final rawName = nameController.text.trim();
              final port = int.parse(portController.text.trim());
              final slug = rawName
                  .toLowerCase()
                  .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
                  .replaceAll(RegExp(r'^-|-$'), '');
              final id = '${slug.isEmpty ? 'svc' : slug}-$port';
              Navigator.of(ctx).pop(
                PortBridgeRule(
                  id: id,
                  name: rawName,
                  targetPort: port,
                ),
              );
            },
            child: const Text('Add Bridge'),
          ),
        ],
      ),
    );

    nameController.dispose();
    portController.dispose();
    if (rule != null) {
      _registry.addBridge(rule);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _registry,
      builder: (context, _) {
        final bridges = _registry.bridges;
        final bridgeEnabled = _registry.isEnabled(PocketExtensionId.portBridge);

        return Scaffold(
          appBar: AppBar(
            title: const Text('AnyLAN Extensions'),
          ),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: <Widget>[
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        'Installed Extensions',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Enable or disable extensions running over your AnyLAN node.',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      const SizedBox(height: 8),
                      for (final ext in PocketExtensionId.values) ...<Widget>[
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(ext.displayName),
                          subtitle: Text(ext.description),
                          value: _registry.isEnabled(ext),
                          onChanged: (val) => _registry.setEnabled(ext, val),
                        ),
                        if (ext == PocketExtensionId.supernode &&
                            _registry.isEnabled(ext))
                          ValueListenableBuilder<int>(
                            valueListenable:
                                widget.server.supernodeHub.peerCountNotifier,
                            builder: (_, count, _) => Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: Chip(
                                avatar: const Icon(Icons.hub_outlined, size: 18),
                                label: Text(
                                  '$count CGNAT / P2P peer(s) registered on Supernode',
                                ),
                              ),
                            ),
                          ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Text(
                                  'Local Port Bridges',
                                  style: Theme.of(context).textTheme.titleMedium,
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  'Expose any local server (e.g. Spring Boot, web UI) to connected peers.',
                                  style: Theme.of(context).textTheme.bodySmall,
                                ),
                              ],
                            ),
                          ),
                          FilledButton.tonalIcon(
                            onPressed: bridgeEnabled ? _promptAddBridge : null,
                            icon: const Icon(Icons.add),
                            label: const Text('Add Port'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      if (bridges.isEmpty)
                        Text(
                          'No local ports bridged yet. Tap "Add Port" to share a local service.',
                          style: Theme.of(context).textTheme.bodySmall,
                        )
                      else
                        for (final rule in bridges)
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: const Icon(Icons.lan_outlined),
                            title: Text(rule.name),
                            subtitle: Text('127.0.0.1:${rule.targetPort}'),
                            trailing: Wrap(
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: <Widget>[
                                Switch(
                                  value: rule.enabled && bridgeEnabled,
                                  onChanged: bridgeEnabled
                                      ? (val) =>
                                          _registry.toggleBridge(rule.id, val)
                                      : null,
                                ),
                                IconButton(
                                  onPressed: () =>
                                      _registry.removeBridge(rule.id),
                                  icon: const Icon(Icons.delete_outline),
                                  tooltip: 'Remove Bridge',
                                ),
                              ],
                            ),
                          ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
