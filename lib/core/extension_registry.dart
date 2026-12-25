import 'package:flutter/foundation.dart';

/// Built-in extension identifiers running over the AnyLAN base node.
enum PocketExtensionId {
  fileNas('nas', 'PocketNAS', 'Share folders, browse & stream files over HTTP/206'),
  watchParty('watch_party', 'Watch Party Sync', 'Synchronized room playback across peers'),
  portBridge('port_bridge', 'Local Port Bridge', 'Expose local PC/LAN services over the node link'),
  supernode('supernode', 'Supernode Relay', 'Coordinate signaling & relay traffic for CGNAT friends');

  const PocketExtensionId(this.wireId, this.displayName, this.description);

  final String wireId;
  final String displayName;
  final String description;
}

/// Configuration for a single local TCP/HTTP service bridged by the Port Bridge extension.
class PortBridgeRule {
  /// Creates a [PortBridgeRule].
  const PortBridgeRule({
    required this.id,
    required this.name,
    required this.targetPort,
    this.enabled = true,
  });

  factory PortBridgeRule.fromJson(Map<String, dynamic> json) {
    return PortBridgeRule(
      id: json['id'] as String? ?? '',
      name: json['name'] as String? ?? 'Service',
      targetPort: (json['targetPort'] as num?)?.toInt() ?? 8081,
      enabled: json['enabled'] as bool? ?? true,
    );
  }

  final String id;
  final String name;
  final int targetPort;
  final bool enabled;

  PortBridgeRule copyWith({
    String? name,
    int? targetPort,
    bool? enabled,
  }) {
    return PortBridgeRule(
      id: id,
      name: name ?? this.name,
      targetPort: targetPort ?? this.targetPort,
      enabled: enabled ?? this.enabled,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'id': id,
      'name': name,
      'targetPort': targetPort,
      'enabled': enabled,
    };
  }
}

/// Registry tracking which extensions and port-bridge rules are active on this node.
class ExtensionRegistry extends ChangeNotifier {
  /// Creates an [ExtensionRegistry].
  ExtensionRegistry({
    bool enableFileNas = true,
    bool enableWatchParty = true,
    bool enablePortBridge = true,
    bool enableSupernode = true,
    List<PortBridgeRule> bridges = const <PortBridgeRule>[],
  })  : _enabled = <PocketExtensionId, bool>{
          PocketExtensionId.fileNas: enableFileNas,
          PocketExtensionId.watchParty: enableWatchParty,
          PocketExtensionId.portBridge: enablePortBridge,
          PocketExtensionId.supernode: enableSupernode,
        },
        _bridges = List<PortBridgeRule>.from(bridges);

  final Map<PocketExtensionId, bool> _enabled;
  final List<PortBridgeRule> _bridges;

  /// Returns `true` if [id] is enabled on this node.
  bool isEnabled(PocketExtensionId id) => _enabled[id] ?? false;

  /// Active local port bridge rules.
  List<PortBridgeRule> get bridges => List<PortBridgeRule>.unmodifiable(_bridges);

  /// Toggles an extension on or off.
  void setEnabled(PocketExtensionId id, bool enabled) {
    if (_enabled[id] == enabled) return;
    _enabled[id] = enabled;
    notifyListeners();
  }

  /// Adds or replaces a [PortBridgeRule].
  void addBridge(PortBridgeRule rule) {
    _bridges.removeWhere((b) => b.id == rule.id);
    _bridges.add(rule);
    notifyListeners();
  }

  /// Removes a bridge rule by [id].
  void removeBridge(String id) {
    final before = _bridges.length;
    _bridges.removeWhere((b) => b.id == id);
    if (_bridges.length != before) {
      notifyListeners();
    }
  }

  /// Toggles an existing bridge rule.
  void toggleBridge(String id, bool enabled) {
    final idx = _bridges.indexWhere((b) => b.id == id);
    if (idx == -1) return;
    _bridges[idx] = _bridges[idx].copyWith(enabled: enabled);
    notifyListeners();
  }

  /// Serializes active extensions and bridges for `GET /api/extensions`.
  Map<String, dynamic> toCapabilityJson() {
    return <String, dynamic>{
      'extensions': <String, bool>{
        for (final id in PocketExtensionId.values) id.wireId: isEnabled(id),
      },
      'bridges': isEnabled(PocketExtensionId.portBridge)
          ? _bridges.where((b) => b.enabled).map((b) => b.toJson()).toList()
          : const <Map<String, dynamic>>[],
    };
  }
}
