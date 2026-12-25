/// Defines who is allowed to control watch-party playback.
enum ControllerMode {
  hostOnly('host_only'),
  everyone('everyone');

  const ControllerMode(this.wireValue);

  /// Wire string sent inside WebSocket JSON payloads.
  final String wireValue;

  /// Parses a [ControllerMode] from its wire string or boolean flag.
  static ControllerMode fromWire(String? value) {
    return value == 'everyone' ? ControllerMode.everyone : ControllerMode.hostOnly;
  }
}

/// Supported WebSocket sync event types exchanged between host and clients.
abstract final class SyncEventType {
  static const String state = 'state';
  static const String load = 'load';
  static const String play = 'play';
  static const String pause = 'pause';
  static const String seek = 'seek';
  static const String peerCount = 'peer_count';
  static const String controllerMode = 'controller_mode';
  static const String ping = 'ping';
  static const String pong = 'pong';
  static const String error = 'error';
}

/// Authoritative playback state held by the host's [SyncHub].
class RoomPlaybackState {
  /// Creates an immutable playback state snapshot.
  const RoomPlaybackState({
    this.currentFile,
    this.isPlaying = false,
    this.position = 0.0,
    required this.updatedAt,
    this.controllerMode = ControllerMode.hostOnly,
  });

  /// Creates an initial idle playback state.
  factory RoomPlaybackState.initial({
    ControllerMode controllerMode = ControllerMode.hostOnly,
  }) {
    return RoomPlaybackState(
      updatedAt: DateTime.now().millisecondsSinceEpoch,
      controllerMode: controllerMode,
    );
  }

  /// Relative path of the currently loaded video, or `null` when idle.
  final String? currentFile;

  /// Whether playback is currently active.
  final bool isPlaying;

  /// Playback offset in seconds at [updatedAt].
  final double position;

  /// Host Unix timestamp in milliseconds when [position] / [isPlaying] was recorded.
  final int updatedAt;

  /// Who can emit `load`, `play`, `pause`, and `seek` commands.
  final ControllerMode controllerMode;

  /// Estimates the live playback position at [atEpochMs] (defaulting to now).
  double projectedPosition({int? atEpochMs}) {
    if (!isPlaying || currentFile == null) {
      return position;
    }
    final now = atEpochMs ?? DateTime.now().millisecondsSinceEpoch;
    final elapsedSeconds = (now - updatedAt) / 1000.0;
    if (elapsedSeconds <= 0) {
      return position;
    }
    return position + elapsedSeconds;
  }

  /// Returns a modified copy of this playback state.
  RoomPlaybackState copyWith({
    String? currentFile,
    bool clearCurrentFile = false,
    bool? isPlaying,
    double? position,
    int? updatedAt,
    ControllerMode? controllerMode,
  }) {
    return RoomPlaybackState(
      currentFile: clearCurrentFile ? null : (currentFile ?? this.currentFile),
      isPlaying: isPlaying ?? this.isPlaying,
      position: position ?? this.position,
      updatedAt: updatedAt ?? this.updatedAt,
      controllerMode: controllerMode ?? this.controllerMode,
    );
  }

  /// Serializes the authoritative room playback fields to JSON.
  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'currentFile': currentFile,
      'isPlaying': isPlaying,
      'position': position,
      'updatedAt': updatedAt,
      'controllerMode': controllerMode.wireValue,
    };
  }
}

/// JSON message envelope used over the `/ws` watch-party WebSocket channel.
class SyncMessage {
  /// Creates a [SyncMessage].
  const SyncMessage({
    required this.type,
    this.currentFile,
    this.isPlaying,
    this.position,
    this.updatedAt,
    this.controllerMode,
    this.peerCount,
    this.isHost,
    this.serverNow,
    this.clientTime,
    this.error,
  });

  /// Parses an incoming WebSocket JSON payload.
  factory SyncMessage.fromJson(Map<String, dynamic> json) {
    return SyncMessage(
      type: json['type'] as String? ?? '',
      currentFile: json['currentFile'] as String?,
      isPlaying: json['isPlaying'] as bool?,
      position: (json['position'] as num?)?.toDouble(),
      updatedAt: (json['updatedAt'] as num?)?.toInt(),
      controllerMode: json['controllerMode'] != null
          ? ControllerMode.fromWire(json['controllerMode'] as String?)
          : null,
      peerCount: (json['peerCount'] as num?)?.toInt(),
      isHost: json['isHost'] as bool?,
      serverNow: (json['serverNow'] as num?)?.toInt(),
      clientTime: (json['clientTime'] as num?)?.toInt(),
      error: json['error'] as String?,
    );
  }

  /// Constructs a message carrying the full [RoomPlaybackState].
  factory SyncMessage.fromState({
    required String type,
    required RoomPlaybackState state,
    int? peerCount,
    bool? isHost,
    int? serverNow,
  }) {
    return SyncMessage(
      type: type,
      currentFile: state.currentFile,
      isPlaying: state.isPlaying,
      position: state.position,
      updatedAt: state.updatedAt,
      controllerMode: state.controllerMode,
      peerCount: peerCount,
      isHost: isHost,
      serverNow: serverNow ?? DateTime.now().millisecondsSinceEpoch,
    );
  }

  final String type;
  final String? currentFile;
  final bool? isPlaying;
  final double? position;
  final int? updatedAt;
  final ControllerMode? controllerMode;
  final int? peerCount;
  final bool? isHost;
  final int? serverNow;
  final int? clientTime;
  final String? error;

  /// Encodes non-null fields to a JSON-compatible map.
  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'type': type,
      if (currentFile != null || type == SyncEventType.state || type == SyncEventType.load)
        'currentFile': currentFile,
      if (isPlaying != null) 'isPlaying': isPlaying,
      if (position != null) 'position': position,
      if (updatedAt != null) 'updatedAt': updatedAt,
      if (controllerMode != null) 'controllerMode': controllerMode!.wireValue,
      if (peerCount != null) 'peerCount': peerCount,
      if (isHost != null) 'isHost': isHost,
      if (serverNow != null) 'serverNow': serverNow,
      if (clientTime != null) 'clientTime': clientTime,
      if (error != null) 'error': error,
    };
  }
}
