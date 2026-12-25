import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/network_probe.dart';
import '../server/nas_server.dart';
import '../services/nas_client.dart';
import '../services/network_service.dart';
import 'client_dashboard.dart';
import 'extensions_tab.dart';
import 'host_dashboard.dart';

/// Top-level PocketNAS Base App shell with Host, Client, and Extensions tabs.
class HomeShell extends StatefulWidget {
  const HomeShell({
    super.key,
    this.server,
    this.networkService,
    this.networkProbe,
    this.wakelockHandler,
    this.client,
    this.downloadDirectoryPicker,
    this.initialIndex = 0,
  });

  final NasServer? server;
  final NetworkService? networkService;
  final NetworkProbe? networkProbe;
  final WakelockHandler? wakelockHandler;
  final NasClient? client;
  final DownloadDirectoryPicker? downloadDirectoryPicker;
  final int initialIndex;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  late final NasServer _server;
  late final bool _ownsServer;
  late int _selectedIndex;

  @override
  void initState() {
    super.initState();
    _ownsServer = widget.server == null;
    _server = widget.server ?? NasServer();
    _selectedIndex = widget.initialIndex;
  }

  @override
  void dispose() {
    if (_ownsServer) {
      unawaited(_server.dispose());
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _selectedIndex,
        children: <Widget>[
          HostDashboard(
            server: _server,
            networkService: widget.networkService,
            networkProbe: widget.networkProbe,
            wakelockHandler: widget.wakelockHandler,
          ),
          ClientDashboard(
            client: widget.client,
            directoryPicker: widget.downloadDirectoryPicker,
          ),
          ExtensionsTab(server: _server),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _selectedIndex,
        onDestinationSelected: (index) {
          setState(() => _selectedIndex = index);
        },
        destinations: const <NavigationDestination>[
          NavigationDestination(
            icon: Icon(Icons.dns_outlined),
            selectedIcon: Icon(Icons.dns),
            label: 'Host',
          ),
          NavigationDestination(
            icon: Icon(Icons.folder_shared_outlined),
            selectedIcon: Icon(Icons.folder_shared),
            label: 'Client',
          ),
          NavigationDestination(
            icon: Icon(Icons.extension_outlined),
            selectedIcon: Icon(Icons.extension),
            label: 'Extensions',
          ),
        ],
      ),
    );
  }
}
