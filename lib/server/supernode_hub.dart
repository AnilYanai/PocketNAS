import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// Candidate network endpoint advertised by a peer to the Supernode.
class PeerEndpointCandidate {
  /// Creates a [PeerEndpointCandidate].
  const PeerEndpointCandidate({
    required this.peerId,
    this.displayName = 'Peer',
    this.lanIp,
    this.lanPort,
    this.publicIp,
    this.publicPort,
    this.natType = 'unknown',
  });

  factory PeerEndpointCandidate.fromJson(Map<String, dynamic> json) {
    return PeerEndpointCandidate(
      peerId: json['peerId'] as String? ?? '',
      displayName: json['displayName'] as String? ?? 'Peer',
      lanIp: json['lanIp'] as String?,
      lanPort: (json['lanPort'] as num?)?.toInt(),
      publicIp: json['publicIp'] as String?,
      publicPort: (json['publicPort'] as num?)?.toInt(),
      natType: json['natType'] as String? ?? 'unknown',
    );
  }

  final String peerId;
  final String displayName;
  final String? lanIp;
  final int? lanPort;
  final String? publicIp;
  final int? publicPort;
  final String natType;

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'peerId': peerId,
      'displayName': displayName,
      'lanIp': lanIp,
      'lanPort': lanPort,
      'publicIp': publicIp,
      'publicPort': publicPort,
      'natType': natType,
    };
  }
}

class _SupernodeClient {
  _SupernodeClient(this.channel, this.id);

  final WebSocketChannel channel;
  final String id;
  PeerEndpointCandidate? candidate;
}

/// Supernode extension hub: exchanges peer endpoints & relays CGNAT packets.
class SupernodeHub {
  final Map<String, _SupernodeClient> _clients = <String, _SupernodeClient>{};
  int _seq = 0;

  /// Reactive number of peers currently registered on this Supernode.
  final ValueNotifier<int> peerCountNotifier = ValueNotifier<int>(0);

  /// Active registered peer descriptors.
  List<PeerEndpointCandidate> get activePeers => _clients.values
      .map((c) => c.candidate)
      .whereType<PeerEndpointCandidate>()
      .toList();

  /// Shelf WebSocket handler mounted at `GET /supernode/ws`.
  Handler buildHandler() {
    return (Request request) {
      final wsHandler = webSocketHandler((WebSocketChannel channel, _) {
        _handleConnection(channel);
      });
      return wsHandler(request);
    };
  }

  void _handleConnection(WebSocketChannel channel) {
    final assignedId = 'peer-${++_seq}';
    final client = _SupernodeClient(channel, assignedId);
    _clients[assignedId] = client;
    peerCountNotifier.value = _clients.length;

    _send(client, <String, dynamic>{
      'type': 'welcome',
      'peerId': assignedId,
      'peers': activePeers.map((p) => p.toJson()).toList(),
    });

    channel.stream.listen(
      (raw) {
        if (raw is! String) return;
        _handleMessage(client, raw);
      },
      onDone: () => _removeClient(client),
      onError: (_) => _removeClient(client),
      cancelOnError: true,
    );
  }

  void _handleMessage(_SupernodeClient sender, String raw) {
    dynamic decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return;
    }
    if (decoded is! Map<String, dynamic>) return;

    final type = decoded['type'] as String? ?? '';
    switch (type) {
      case 'register':
        final rawCand = decoded['candidate'];
        if (rawCand is Map<String, dynamic>) {
          final parsed = PeerEndpointCandidate.fromJson(rawCand);
          sender.candidate = PeerEndpointCandidate(
            peerId: sender.id,
            displayName: parsed.displayName,
            lanIp: parsed.lanIp,
            lanPort: parsed.lanPort,
            publicIp: parsed.publicIp,
            publicPort: parsed.publicPort,
            natType: parsed.natType,
          );
          _broadcastPeers();
        }
      case 'relay':
        final targetId = decoded['targetPeerId'] as String?;
        final channelName = decoded['channel'] as String? ?? 'default';
        final payload = decoded['payload'];
        final envelope = <String, dynamic>{
          'type': 'relayed',
          'fromPeerId': sender.id,
          'channel': channelName,
          'payload': payload,
        };
        if (targetId != null && targetId.isNotEmpty) {
          final target = _clients[targetId];
          if (target != null) {
            _send(target, envelope);
          }
        } else {
          for (final peer in _clients.values) {
            if (peer.id != sender.id) {
              _send(peer, envelope);
            }
          }
        }
      case 'ping':
        _send(sender, <String, dynamic>{
          'type': 'pong',
          'serverNow': DateTime.now().millisecondsSinceEpoch,
        });
    }
  }

  void _broadcastPeers() {
    final list = activePeers.map((p) => p.toJson()).toList();
    for (final client in _clients.values) {
      _send(client, <String, dynamic>{
        'type': 'peers',
        'peers': list,
      });
    }
  }

  void _removeClient(_SupernodeClient client) {
    if (_clients.remove(client.id) != null) {
      peerCountNotifier.value = _clients.length;
      _broadcastPeers();
    }
  }

  void _send(_SupernodeClient client, Map<String, dynamic> payload) {
    try {
      client.channel.sink.add(jsonEncode(payload));
    } catch (_) {
      _removeClient(client);
    }
  }

  /// Closes all connected Supernode peers.
  Future<void> closeAll() async {
    final copy = _clients.values.toList();
    _clients.clear();
    peerCountNotifier.value = 0;
    for (final client in copy) {
      try {
        await client.channel.sink.close();
      } catch (_) {}
    }
  }

  /// Disposes notifiers and active sockets.
  Future<void> dispose() async {
    await closeAll();
    peerCountNotifier.dispose();
  }
}
