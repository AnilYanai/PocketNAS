import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/room_config.dart';
import '../models/sync_message.dart';

class _ConnectedPeer {
  _ConnectedPeer({
    required this.channel,
    required this.isHost,
  });

  final WebSocketChannel channel;
  final bool isHost;
}

/// Manages WebSocket watch-party connections and authoritative playback state.
class SyncHub {
  /// Creates a [SyncHub] with an initial [controllerMode] and optional [hostSecret].
  SyncHub({
    ControllerMode controllerMode = ControllerMode.hostOnly,
    String? hostSecret,
  })  : _hostSecret = hostSecret ?? RoomConfig.generateToken(byteLength: 18),
        _state = RoomPlaybackState.initial(controllerMode: controllerMode);

  final String _hostSecret;
  final Set<_ConnectedPeer> _peers = <_ConnectedPeer>{};

  RoomPlaybackState _state;

  /// Reactive connected viewer count for the Flutter Host Dashboard.
  final ValueNotifier<int> peerCountNotifier = ValueNotifier<int>(0);

  /// Reactive playback state notifier for the Flutter Host Dashboard remote.
  late final ValueNotifier<RoomPlaybackState> stateNotifier =
      ValueNotifier<RoomPlaybackState>(_state);

  /// Ephemeral host key enabling a local browser tab to retain host privileges
  /// even when `controllerMode` is [ControllerMode.hostOnly].
  String get hostSecret => _hostSecret;

  /// Current authoritative playback state.
  RoomPlaybackState get state => _state;

  /// Current number of connected WebSocket clients.
  int get peerCount => _peers.length;

  /// Creates the Shelf WebSocket handler mounted at `GET /ws`.
  Handler buildHandler() {
    return (Request request) {
      final suppliedHostKey = request.url.queryParameters['host'];
      final isHost =
          suppliedHostKey != null && suppliedHostKey == _hostSecret;

      final wsHandler = webSocketHandler((WebSocketChannel channel, _) {
        _handleNewConnection(channel, isHost: isHost);
      });
      return wsHandler(request);
    };
  }

  /// Updates who can control playback and broadcasts the new state.
  void setControllerMode(ControllerMode mode) {
    if (_state.controllerMode == mode) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _updateState(
      _state.copyWith(
        position: _state.projectedPosition(atEpochMs: now),
        updatedAt: now,
        controllerMode: mode,
      ),
    );
    _broadcast(
      SyncMessage.fromState(
        type: SyncEventType.controllerMode,
        state: _state,
        peerCount: _peers.length,
        serverNow: now,
      ),
    );
  }

  /// Host-triggered load of a new video file (starts paused or playing at 0s).
  void hostLoad(String relativePath, {bool autoPlay = true}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    _updateState(
      _state.copyWith(
        currentFile: relativePath,
        isPlaying: autoPlay,
        position: 0.0,
        updatedAt: now,
      ),
    );
    _broadcast(
      SyncMessage.fromState(
        type: SyncEventType.load,
        state: _state,
        peerCount: _peers.length,
        serverNow: now,
      ),
    );
  }

  /// Host-triggered play at optional [position] seconds.
  void hostPlay({double? position}) {
    if (_state.currentFile == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _updateState(
      _state.copyWith(
        isPlaying: true,
        position: max(0.0, position ?? _state.projectedPosition(atEpochMs: now)),
        updatedAt: now,
      ),
    );
    _broadcast(
      SyncMessage.fromState(
        type: SyncEventType.play,
        state: _state,
        peerCount: _peers.length,
        serverNow: now,
      ),
    );
  }

  /// Host-triggered pause at optional [position] seconds.
  void hostPause({double? position}) {
    if (_state.currentFile == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _updateState(
      _state.copyWith(
        isPlaying: false,
        position: max(0.0, position ?? _state.projectedPosition(atEpochMs: now)),
        updatedAt: now,
      ),
    );
    _broadcast(
      SyncMessage.fromState(
        type: SyncEventType.pause,
        state: _state,
        peerCount: _peers.length,
        serverNow: now,
      ),
    );
  }

  /// Host-triggered seek to [position] seconds.
  void hostSeek(double position) {
    if (_state.currentFile == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _updateState(
      _state.copyWith(
        position: max(0.0, position),
        updatedAt: now,
      ),
    );
    _broadcast(
      SyncMessage.fromState(
        type: SyncEventType.seek,
        state: _state,
        peerCount: _peers.length,
        serverNow: now,
      ),
    );
  }

  /// Disconnects all non-host WebSocket guests (used when regenerating room token).
  Future<void> kickGuests() async {
    final guests = _peers.where((p) => !p.isHost).toList();
    for (final guest in guests) {
      _peers.remove(guest);
      unawaited(
        guest.channel.sink.close(4001, 'Room token rotated').catchError((_) {}),
      );
    }
    _syncPeerCountNotifier();
    _broadcastPeerCount();
  }

  /// Closes all connected WebSocket clients.
  Future<void> closeAll() async {
    final all = _peers.toList();
    _peers.clear();
    _syncPeerCountNotifier();
    for (final peer in all) {
      unawaited(
        peer.channel.sink.close(1000, 'Server stopped').catchError((_) {}),
      );
    }
  }

  void dispose() {
    peerCountNotifier.dispose();
    stateNotifier.dispose();
  }

  void _handleNewConnection(WebSocketChannel channel, {required bool isHost}) {
    final peer = _ConnectedPeer(channel: channel, isHost: isHost);
    _peers.add(peer);
    _syncPeerCountNotifier();

    final now = DateTime.now().millisecondsSinceEpoch;
    // Immediately send authoritative room state so late joiners jump to live timestamp.
    _sendToPeer(
      peer,
      SyncMessage.fromState(
        type: SyncEventType.state,
        state: _state,
        peerCount: _peers.length,
        isHost: isHost,
        serverNow: now,
      ),
    );
    _broadcastPeerCount();

    channel.stream.listen(
      (dynamic raw) => _handleIncomingMessage(peer, raw),
      onDone: () => _removePeer(peer),
      onError: (_) => _removePeer(peer),
      cancelOnError: true,
    );
  }

  void _handleIncomingMessage(_ConnectedPeer sender, dynamic raw) {
    if (raw is! String) return;

    Map<String, dynamic> decoded;
    try {
      final parsed = jsonDecode(raw);
      if (parsed is! Map<String, dynamic>) return;
      decoded = parsed;
    } on FormatException {
      return;
    }

    final message = SyncMessage.fromJson(decoded);
    final now = DateTime.now().millisecondsSinceEpoch;

    if (message.type == SyncEventType.ping) {
      _sendToPeer(
        sender,
        SyncMessage(
          type: SyncEventType.pong,
          clientTime: message.clientTime,
          serverNow: now,
        ),
      );
      return;
    }

    final isPlaybackCommand = message.type == SyncEventType.load ||
        message.type == SyncEventType.play ||
        message.type == SyncEventType.pause ||
        message.type == SyncEventType.seek;

    if (!isPlaybackCommand) return;

    if (!sender.isHost && _state.controllerMode == ControllerMode.hostOnly) {
      _sendToPeer(
        sender,
        SyncMessage.fromState(
          type: SyncEventType.error,
          state: _state,
          peerCount: _peers.length,
          serverNow: now,
        ),
      );
      return;
    }

    switch (message.type) {
      case SyncEventType.load:
        final file = message.currentFile;
        if (file == null || file.isEmpty) return;
        _updateState(
          _state.copyWith(
            currentFile: file,
            isPlaying: message.isPlaying ?? true,
            position: max(0.0, message.position ?? 0.0),
            updatedAt: now,
          ),
        );
        break;
      case SyncEventType.play:
        if (_state.currentFile == null && message.currentFile == null) return;
        _updateState(
          _state.copyWith(
            currentFile: message.currentFile ?? _state.currentFile,
            isPlaying: true,
            position: max(
              0.0,
              message.position ?? _state.projectedPosition(atEpochMs: now),
            ),
            updatedAt: now,
          ),
        );
        break;
      case SyncEventType.pause:
        if (_state.currentFile == null) return;
        _updateState(
          _state.copyWith(
            isPlaying: false,
            position: max(
              0.0,
              message.position ?? _state.projectedPosition(atEpochMs: now),
            ),
            updatedAt: now,
          ),
        );
        break;
      case SyncEventType.seek:
        if (_state.currentFile == null) return;
        _updateState(
          _state.copyWith(
            position: max(0.0, message.position ?? _state.position),
            updatedAt: now,
          ),
        );
        break;
    }

    _broadcast(
      SyncMessage.fromState(
        type: message.type,
        state: _state,
        peerCount: _peers.length,
        serverNow: now,
      ),
    );
  }

  void _removePeer(_ConnectedPeer peer) {
    if (_peers.remove(peer)) {
      _syncPeerCountNotifier();
      _broadcastPeerCount();
    }
  }

  void _updateState(RoomPlaybackState next) {
    _state = next;
    stateNotifier.value = next;
  }

  void _syncPeerCountNotifier() {
    peerCountNotifier.value = _peers.length;
  }

  void _broadcastPeerCount() {
    _broadcast(
      SyncMessage(
        type: SyncEventType.peerCount,
        peerCount: _peers.length,
        serverNow: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  void _broadcast(SyncMessage message) {
    final payload = jsonEncode(message.toJson());
    for (final peer in _peers.toList()) {
      try {
        peer.channel.sink.add(payload);
      } catch (_) {
        _removePeer(peer);
      }
    }
  }

  void _sendToPeer(_ConnectedPeer peer, SyncMessage message) {
    try {
      peer.channel.sink.add(jsonEncode(message.toJson()));
    } catch (_) {
      _removePeer(peer);
    }
  }
}
