import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'stun_client.dart';

const int _magicA = 0x41; // 'A'
const int _magicL = 0x4C; // 'L'
const int _headerSize = 15;
const int _maxPayloadBytes = 1100;
const int _maxWindow = 24;
const int _resumeWindow = 14;

class _PacketType {
  static const int hello = 1;
  static const int helloAck = 2;
  static const int syn = 3;
  static const int data = 4;
  static const int fin = 5;
  static const int ack = 6;
  static const int rst = 7;
  static const int keepalive = 8;
}

Uint8List _encodePacket({
  required int type,
  required int peerTag,
  required int streamId,
  required int seq,
  Uint8List? payload,
}) {
  final bodyLen = payload?.length ?? 0;
  final bytes = Uint8List(_headerSize + bodyLen);
  final view = ByteData.sublistView(bytes);
  bytes[0] = _magicA;
  bytes[1] = _magicL;
  bytes[2] = type;
  view.setUint32(3, peerTag, Endian.big);
  view.setUint32(7, streamId, Endian.big);
  view.setUint32(11, seq, Endian.big);
  if (payload != null && bodyLen > 0) {
    bytes.setRange(_headerSize, _headerSize + bodyLen, payload);
  }
  return bytes;
}

({int type, int peerTag, int streamId, int seq, Uint8List payload})?
    _decodePacket(Uint8List raw) {
  if (raw.length < _headerSize || raw[0] != _magicA || raw[1] != _magicL) {
    return null;
  }
  final view = ByteData.sublistView(raw);
  return (
    type: raw[2],
    peerTag: view.getUint32(3, Endian.big),
    streamId: view.getUint32(7, Endian.big),
    seq: view.getUint32(11, Endian.big),
    payload: Uint8List.sublistView(raw, _headerSize),
  );
}

class _UnackedFrame {
  _UnackedFrame({
    required this.type,
    required this.seq,
    required this.packet,
    required this.sentAtMs,
  });

  final int type;
  final int seq;
  final Uint8List packet;
  int sentAtMs;
  int retries = 0;
}

/// Reliable ordered byte stream multiplexed over a shared UDP socket.
class _ReliableUdpStream {
  _ReliableUdpStream({
    required this.peerTag,
    required this.streamId,
    required this.sendRaw,
    required this.onClosed,
  });

  final int peerTag;
  final int streamId;
  final void Function(Uint8List packet) sendRaw;
  final void Function(int streamId) onClosed;

  Socket? _socket;
  StreamSubscription<Uint8List>? _socketSub;
  Timer? _retryTimer;

  bool _closed = false;
  bool _socketPaused = false;
  int _nextTxSeq = 1;
  int? _localFinSeq;
  int _nextRxSeq = 1;
  int? _remoteFinSeq;

  final Map<int, _UnackedFrame> _txUnacked = <int, _UnackedFrame>{};
  final Map<int, Uint8List> _rxReorder = <int, Uint8List>{};
  final List<Uint8List> _pendingRxBeforeAttach = <Uint8List>[];

  void attachSocket(Socket socket, {bool sendInitialSyn = false}) {
    if (_closed) {
      socket.destroy();
      return;
    }
    _socket = socket;
    _retryTimer ??= Timer.periodic(
      const Duration(milliseconds: 120),
      (_) => _retransmitExpired(),
    );

    if (sendInitialSyn) {
      _enqueueReliable(_PacketType.syn, 0, null);
    }

    if (_pendingRxBeforeAttach.isNotEmpty) {
      for (final queued in _pendingRxBeforeAttach) {
        socket.add(queued);
      }
      _pendingRxBeforeAttach.clear();
    }

    _socketSub = socket.listen(
      _onSocketData,
      onDone: _onSocketDone,
      onError: (_) => reset(),
      cancelOnError: true,
    );
    _maybeCloseRx();
  }

  void _onSocketData(Uint8List chunk) {
    if (_closed || chunk.isEmpty) return;
    var offset = 0;
    while (offset < chunk.length) {
      final end = min(offset + _maxPayloadBytes, chunk.length);
      final slice = Uint8List.fromList(chunk.sublist(offset, end));
      _enqueueReliable(_PacketType.data, _nextTxSeq++, slice);
      offset = end;
    }
    if (_txUnacked.length >= _maxWindow && !_socketPaused) {
      _socketSub?.pause();
      _socketPaused = true;
    }
  }

  void _onSocketDone() {
    if (_closed) return;
    _localFinSeq = _nextTxSeq++;
    _enqueueReliable(_PacketType.fin, _localFinSeq!, null);
    _checkFullClose();
  }

  void _enqueueReliable(int type, int seq, Uint8List? payload) {
    final packet = _encodePacket(
      type: type,
      peerTag: peerTag,
      streamId: streamId,
      seq: seq,
      payload: payload,
    );
    _txUnacked[seq] = _UnackedFrame(
      type: type,
      seq: seq,
      packet: packet,
      sentAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    sendRaw(packet);
  }

  void handleAck(int ackedSeq) {
    if (_closed) return;
    _txUnacked.remove(ackedSeq);
    if (_socketPaused && _txUnacked.length <= _resumeWindow) {
      _socketPaused = false;
      _socketSub?.resume();
    }
    _checkFullClose();
  }

  void handleRemoteData(int seq, Uint8List payload) {
    if (_closed) return;
    _sendAck(seq);
    if (seq < _nextRxSeq) return;
    if (seq == _nextRxSeq) {
      _writeToSocket(payload);
      _nextRxSeq++;
      while (_rxReorder.containsKey(_nextRxSeq)) {
        final nextChunk = _rxReorder.remove(_nextRxSeq)!;
        _writeToSocket(nextChunk);
        _nextRxSeq++;
      }
      _maybeCloseRx();
    } else {
      _rxReorder.putIfAbsent(seq, () => payload);
    }
  }

  void handleRemoteFin(int seq) {
    if (_closed) return;
    _sendAck(seq);
    _remoteFinSeq = seq;
    _maybeCloseRx();
  }

  void _maybeCloseRx() {
    final finSeq = _remoteFinSeq;
    final sock = _socket;
    if (sock != null && finSeq != null && _nextRxSeq >= finSeq) {
      unawaited(sock.close());
      _checkFullClose();
    }
  }

  void _writeToSocket(Uint8List bytes) {
    final sock = _socket;
    if (sock == null) {
      _pendingRxBeforeAttach.add(bytes);
      return;
    }
    try {
      sock.add(bytes);
    } catch (_) {
      reset();
    }
  }

  void _sendAck(int seq) {
    sendRaw(
      _encodePacket(
        type: _PacketType.ack,
        peerTag: peerTag,
        streamId: streamId,
        seq: seq,
      ),
    );
  }

  void _retransmitExpired() {
    if (_closed || _txUnacked.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final frame in _txUnacked.values.toList()) {
      if (now - frame.sentAtMs < 160) continue;
      if (frame.retries >= 25) {
        reset();
        return;
      }
      frame.retries++;
      frame.sentAtMs = now;
      sendRaw(frame.packet);
    }
  }

  void _checkFullClose() {
    if (_closed) return;
    final localDone =
        _localFinSeq != null && !_txUnacked.containsKey(_localFinSeq);
    final remoteDone =
        _remoteFinSeq != null && _nextRxSeq >= _remoteFinSeq!;
    if (localDone && remoteDone) {
      closeSilently();
    }
  }

  void reset() {
    if (_closed) return;
    sendRaw(
      _encodePacket(
        type: _PacketType.rst,
        peerTag: peerTag,
        streamId: streamId,
        seq: 0,
      ),
    );
    closeSilently();
  }

  void closeSilently() {
    if (_closed) return;
    _closed = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    _txUnacked.clear();
    _rxReorder.clear();
    _pendingRxBeforeAttach.clear();
    unawaited(_socketSub?.cancel());
    _socket?.destroy();
    _socket = null;
    onClosed(streamId);
  }
}

class _PeerSession {
  _PeerSession({
    required this.peerTag,
    required this.address,
    required this.port,
  });

  final int peerTag;
  InternetAddress address;
  int port;
  int lastSeenMs = DateTime.now().millisecondsSinceEpoch;
  final Map<int, _ReliableUdpStream> streams = <int, _ReliableUdpStream>{};
}

/// Host-side UDP tunnel sharing one persistent socket with STUN keep-alives.
class UdpTunnelServer {
  RawDatagramSocket? _socket;
  StreamSubscription<RawSocketEvent>? _sub;
  Timer? _stunKeepAliveTimer;

  int _targetPort = 8080;
  String _roomToken = '';
  StunProbeResult _stunResult = const StunProbeResult();

  final Map<int, _PeerSession> _peers = <int, _PeerSession>{};
  final Map<String, Completer<(String ip, int port)>> _pendingStun =
      <String, Completer<(String ip, int port)>>{};

  bool get isRunning => _socket != null;
  int? get localPort => _socket?.port;
  StunProbeResult get stunResult => _stunResult;

  /// Binds one persistent UDP socket, probes STUN, and bridges streams to [targetPort].
  Future<StunProbeResult> start({
    required int targetPort,
    required String roomToken,
    int bindPort = 0,
    bool enableStun = true,
  }) async {
    await stop();
    _targetPort = targetPort;
    _roomToken = roomToken;

    final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, bindPort);
    _socket = socket;
    _sub = socket.listen(_onDatagram);

    if (enableStun) {
      _stunResult = await _probeOnBoundSocket(socket);
      _stunKeepAliveTimer = Timer.periodic(
        const Duration(seconds: 20),
        (_) => unawaited(_refreshStunKeepAlive()),
      );
    } else {
      _stunResult = StunProbeResult(localPort: socket.port);
    }
    return _stunResult;
  }

  /// Updates the active room token without rebinding the UDP socket.
  void updateRoomToken(String roomToken) {
    _roomToken = roomToken;
  }

  Future<void> _refreshStunKeepAlive() async {
    final socket = _socket;
    if (socket == null) return;
    final res = await _queryStunOnSocket(
      socket,
      StunClient.defaultServers[0].$1,
      StunClient.defaultServers[0].$2,
    );
    if (res != null) {
      _stunResult = StunProbeResult(
        publicIp: res.$1,
        publicPort: res.$2,
        localPort: socket.port,
        natType: _stunResult.natType,
        stunServer:
            '${StunClient.defaultServers[0].$1}:${StunClient.defaultServers[0].$2}',
      );
    }
  }

  Future<StunProbeResult> _probeOnBoundSocket(RawDatagramSocket socket) async {
    final first = await _queryStunOnSocket(
      socket,
      StunClient.defaultServers[0].$1,
      StunClient.defaultServers[0].$2,
    );
    if (first == null) {
      return StunProbeResult(localPort: socket.port, natType: NatType.unknown);
    }

    var natType = NatType.coneNat;
    final second = await _queryStunOnSocket(
      socket,
      StunClient.defaultServers[1].$1,
      StunClient.defaultServers[1].$2,
    );
    if (second != null && (second.$1 != first.$1 || second.$2 != first.$2)) {
      natType = NatType.symmetricCgnat;
    }

    if (natType == NatType.coneNat) {
      final fullCone = await _queryStunOnSocket(
        socket,
        StunClient.fullConeProbeServer.$1,
        StunClient.fullConeProbeServer.$2,
        changeIp: true,
        changePort: true,
        timeout: const Duration(milliseconds: 1200),
      );
      if (fullCone != null) {
        natType = NatType.fullConeNat;
      }
    }

    return StunProbeResult(
      publicIp: first.$1,
      publicPort: first.$2,
      localPort: socket.port,
      natType: natType,
      stunServer:
          '${StunClient.defaultServers[0].$1}:${StunClient.defaultServers[0].$2}',
    );
  }

  Future<(String ip, int port)?> _queryStunOnSocket(
    RawDatagramSocket socket,
    String host,
    int port, {
    bool changeIp = false,
    bool changePort = false,
    Duration timeout = const Duration(seconds: 2),
  }) async {
    try {
      final addrs = await InternetAddress.lookup(
        host,
        type: InternetAddressType.IPv4,
      );
      if (addrs.isEmpty) return null;

      final txId = StunClient.randomTransactionId();
      final key = base64UrlEncode(txId);
      final completer = Completer<(String, int)>();
      _pendingStun[key] = completer;

      final packet = StunClient.buildBindingRequest(
        txId,
        changeIp: changeIp,
        changePort: changePort,
      );
      socket.send(packet, addrs.first, port);
      try {
        return await completer.future.timeout(timeout);
      } finally {
        _pendingStun.remove(key);
      }
    } catch (_) {
      return null;
    }
  }

  void _onDatagram(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final socket = _socket;
    if (socket == null) return;

    while (true) {
      final dg = socket.receive();
      if (dg == null) break;

      final packet = _decodePacket(dg.data);
      if (packet != null) {
        _handleTunnelPacket(dg.address, dg.port, packet);
        continue;
      }

      final stun = StunClient.parseBindingResponseAny(dg.data);
      if (stun != null) {
        final completer = _pendingStun.remove(base64UrlEncode(stun.$1));
        if (completer != null && !completer.isCompleted) {
          completer.complete((stun.$2, stun.$3));
        }
      }
    }
  }

  void _handleTunnelPacket(
    InternetAddress addr,
    int port,
    ({int type, int peerTag, int streamId, int seq, Uint8List payload}) pkt,
  ) {
    if (pkt.type == _PacketType.hello) {
      final suppliedToken = utf8.decode(pkt.payload, allowMalformed: true);
      if (_roomToken.isNotEmpty && suppliedToken != _roomToken) {
        return;
      }
      final existing = _peers[pkt.peerTag];
      if (existing != null) {
        existing.address = addr;
        existing.port = port;
        existing.lastSeenMs = DateTime.now().millisecondsSinceEpoch;
      } else {
        _peers[pkt.peerTag] = _PeerSession(
          peerTag: pkt.peerTag,
          address: addr,
          port: port,
        );
      }
      _socket?.send(
        _encodePacket(
          type: _PacketType.helloAck,
          peerTag: pkt.peerTag,
          streamId: 0,
          seq: 0,
        ),
        addr,
        port,
      );
      return;
    }

    final peer = _peers[pkt.peerTag];
    if (peer == null) return;
    peer.address = addr;
    peer.port = port;
    peer.lastSeenMs = DateTime.now().millisecondsSinceEpoch;

    if (pkt.type == _PacketType.keepalive) {
      return;
    }

    if (pkt.type == _PacketType.syn) {
      _socket?.send(
        _encodePacket(
          type: _PacketType.ack,
          peerTag: peer.peerTag,
          streamId: pkt.streamId,
          seq: 0,
        ),
        addr,
        port,
      );
      if (peer.streams.containsKey(pkt.streamId)) return;

      final stream = _ReliableUdpStream(
        peerTag: peer.peerTag,
        streamId: pkt.streamId,
        sendRaw: (bytes) => _socket?.send(bytes, peer.address, peer.port),
        onClosed: (id) => peer.streams.remove(id),
      );
      peer.streams[pkt.streamId] = stream;

      unawaited(
        Socket.connect(InternetAddress.loopbackIPv4, _targetPort).then(
          (sock) => stream.attachSocket(sock),
          onError: (_) => stream.reset(),
        ),
      );
      return;
    }

    final stream = peer.streams[pkt.streamId];
    if (stream == null) return;

    switch (pkt.type) {
      case _PacketType.data:
        stream.handleRemoteData(pkt.seq, pkt.payload);
      case _PacketType.fin:
        stream.handleRemoteFin(pkt.seq);
      case _PacketType.ack:
        stream.handleAck(pkt.seq);
      case _PacketType.rst:
        stream.closeSilently();
    }
  }

  /// Stops the UDP tunnel and closes all bridged streams.
  Future<void> stop() async {
    _stunKeepAliveTimer?.cancel();
    _stunKeepAliveTimer = null;
    for (final peer in _peers.values) {
      for (final stream in peer.streams.values.toList()) {
        stream.closeSilently();
      }
    }
    _peers.clear();
    _pendingStun.clear();
    await _sub?.cancel();
    _sub = null;
    _socket?.close();
    _socket = null;
  }
}

/// Client-side UDP tunnel exposing a local `127.0.0.1` loopback proxy port.
class UdpTunnelClient {
  UdpTunnelClient._(
    this._udpSocket,
    this._proxyServer,
    this._remoteAddress,
    this._remotePort,
    this._peerTag,
  );

  final RawDatagramSocket _udpSocket;
  final ServerSocket _proxyServer;
  final InternetAddress _remoteAddress;
  final int _remotePort;
  final int _peerTag;

  final Map<int, _ReliableUdpStream> _streams = <int, _ReliableUdpStream>{};
  int _nextStreamId = 1;
  StreamSubscription<RawSocketEvent>? _udpSub;
  StreamSubscription<Socket>? _tcpSub;
  Timer? _keepAliveTimer;
  bool _closed = false;

  /// Local loopback port (`127.0.0.1:<localProxyPort>`) for HTTP/extension clients.
  int get localProxyPort => _proxyServer.port;

  /// Local base URI (`http://127.0.0.1:<localProxyPort>`).
  Uri get localBaseUri => Uri.parse('http://127.0.0.1:$localProxyPort');

  /// Connects over UDP to Host's STUN/LAN endpoint and starts a local proxy.
  static Future<UdpTunnelClient> connect({
    required String host,
    required int port,
    required String roomToken,
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final addresses = await InternetAddress.lookup(
      host,
      type: InternetAddressType.IPv4,
    );
    if (addresses.isEmpty) {
      throw SocketException('Could not resolve $host');
    }
    final remoteAddr = addresses.first;

    final udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final peerTag = Random.secure().nextInt(0x7FFFFFFF) + 1;
    final helloPacket = _encodePacket(
      type: _PacketType.hello,
      peerTag: peerTag,
      streamId: 0,
      seq: 0,
      payload: Uint8List.fromList(utf8.encode(roomToken)),
    );

    final handshake = Completer<void>();
    final client = UdpTunnelClient._(
      udp,
      proxy,
      remoteAddr,
      port,
      peerTag,
    );
    client._start(handshake);

    udp.send(helloPacket, remoteAddr, port);
    final retryTimer = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => udp.send(helloPacket, remoteAddr, port),
    );

    try {
      await handshake.future.timeout(timeout);
    } catch (_) {
      retryTimer.cancel();
      await client.close();
      rethrow;
    }

    retryTimer.cancel();
    return client;
  }

  void _start(Completer<void> handshake) {
    _udpSub = _udpSocket.listen((event) {
      if (event != RawSocketEvent.read) return;
      while (true) {
        final dg = _udpSocket.receive();
        if (dg == null) break;
        final pkt = _decodePacket(dg.data);
        if (pkt == null || pkt.peerTag != _peerTag) continue;
        if (pkt.type == _PacketType.helloAck) {
          if (!handshake.isCompleted) handshake.complete();
          continue;
        }
        final stream = _streams[pkt.streamId];
        if (stream == null) continue;
        switch (pkt.type) {
          case _PacketType.data:
            stream.handleRemoteData(pkt.seq, pkt.payload);
          case _PacketType.fin:
            stream.handleRemoteFin(pkt.seq);
          case _PacketType.ack:
            stream.handleAck(pkt.seq);
          case _PacketType.rst:
            stream.closeSilently();
        }
      }
    });

    _tcpSub = _proxyServer.listen((Socket localSocket) {
      final streamId = _nextStreamId++;
      final stream = _ReliableUdpStream(
        peerTag: _peerTag,
        streamId: streamId,
        sendRaw: (bytes) {
          if (!_closed) {
            _udpSocket.send(bytes, _remoteAddress, _remotePort);
          }
        },
        onClosed: (id) => _streams.remove(id),
      );
      _streams[streamId] = stream;
      stream.attachSocket(localSocket, sendInitialSyn: true);
    });

    _keepAliveTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!_closed) {
        _udpSocket.send(
          _encodePacket(
            type: _PacketType.keepalive,
            peerTag: _peerTag,
            streamId: 0,
            seq: 0,
          ),
          _remoteAddress,
          _remotePort,
        );
      }
    });
  }

  /// Closes the local proxy and UDP tunnel.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    for (final stream in _streams.values.toList()) {
      stream.closeSilently();
    }
    _streams.clear();
    await _tcpSub?.cancel();
    await _udpSub?.cancel();
    await _proxyServer.close();
    _udpSocket.close();
  }
}
