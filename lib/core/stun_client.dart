import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// Classified NAT behavior observed via STUN probes.
enum NatType {
  /// No NAT detected or local address equals STUN mapped address.
  openInternet,

  /// Endpoint-independent mapping & filtering (1-step UDP connect works).
  fullConeNat,

  /// Mapped public port remained consistent across multiple STUN servers (punchable).
  coneNat,

  /// Mapped public port changed per destination (strict CGNAT; needs relay).
  symmetricCgnat,

  /// STUN probe timed out or could not complete (offline or UDP blocked).
  unknown,
}

/// Result of a STUN public-endpoint discovery probe.
class StunProbeResult {
  /// Creates a [StunProbeResult].
  const StunProbeResult({
    this.publicIp,
    this.publicPort,
    this.localPort,
    this.natType = NatType.unknown,
    this.stunServer,
  });

  final String? publicIp;
  final int? publicPort;
  final int? localPort;
  final NatType natType;
  final String? stunServer;

  bool get hasPublicEndpoint => publicIp != null && publicPort != null;
}

/// Lightweight RFC 5389 STUN client discovering mapped public IP:port and NAT type.
class StunClient {
  /// Default public STUN servers (used only for 50-byte echo discovery).
  static const List<(String host, int port)> defaultServers = <(String, int)>[
    ('stun.l.google.com', 19302),
    ('stun.cloudflare.com', 3478),
  ];

  static const int _bindingRequestType = 0x0001;
  static const int _bindingSuccessType = 0x0101;
  static const int _magicCookie = 0x2112A442;
  static const int _attrMappedAddress = 0x0001;
  static const int _attrChangeRequest = 0x0003;
  static const int _attrXorMappedAddress = 0x0020;

  /// RFC 5780 server supporting `CHANGE-REQUEST` for Full-Cone detection.
  static const (String host, int port) fullConeProbeServer =
      ('stun.voipstunt.com', 3478);

  /// Generates a random 12-byte STUN transaction ID.
  static Uint8List randomTransactionId() => _randomTransactionId();

  /// Probes [servers] from a single UDP socket to detect public IP:port & NAT type.
  Future<StunProbeResult> probe({
    List<(String host, int port)> servers = defaultServers,
    Duration timeout = const Duration(seconds: 2),
    int bindPort = 0,
  }) async {
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, bindPort);
      final localPort = socket.port;

      final first = servers.isNotEmpty
          ? await _queryOnSocket(socket, servers[0].$1, servers[0].$2, timeout)
          : null;
      if (first == null) {
        return StunProbeResult(localPort: localPort, natType: NatType.unknown);
      }

      NatType natType = NatType.coneNat;
      if (servers.length > 1) {
        final second = await _queryOnSocket(
          socket,
          servers[1].$1,
          servers[1].$2,
          timeout,
        );
        if (second != null &&
            (second.$1 != first.$1 || second.$2 != first.$2)) {
          natType = NatType.symmetricCgnat;
        }
      }

      if (natType == NatType.coneNat) {
        final fullConeReply = await _queryOnSocket(
          socket,
          fullConeProbeServer.$1,
          fullConeProbeServer.$2,
          const Duration(milliseconds: 1200),
          changeIp: true,
          changePort: true,
        );
        if (fullConeReply != null) {
          natType = NatType.fullConeNat;
        }
      }

      return StunProbeResult(
        publicIp: first.$1,
        publicPort: first.$2,
        localPort: localPort,
        natType: natType,
        stunServer: '${servers[0].$1}:${servers[0].$2}',
      );
    } catch (_) {
      return const StunProbeResult(natType: NatType.unknown);
    } finally {
      socket?.close();
    }
  }

  /// Sends a single STUN Binding Request on [socket] and parses the mapped address.
  Future<(String ip, int port)?> queryOnSocket(
    RawDatagramSocket socket,
    String host,
    int port, {
    Duration timeout = const Duration(seconds: 2),
  }) {
    return _queryOnSocket(socket, host, port, timeout);
  }

  Future<(String ip, int port)?> _queryOnSocket(
    RawDatagramSocket socket,
    String host,
    int port,
    Duration timeout, {
    bool changeIp = false,
    bool changePort = false,
  }) async {
    try {
      final addresses = await InternetAddress.lookup(
        host,
        type: InternetAddressType.IPv4,
      );
      if (addresses.isEmpty) return null;
      final target = addresses.first;

      final txId = _randomTransactionId();
      final packet = buildBindingRequest(
        txId,
        changeIp: changeIp,
        changePort: changePort,
      );

      final completer = Completer<(String, int)?>();
      late final StreamSubscription<RawSocketEvent> sub;
      sub = socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final datagram = socket.receive();
        if (datagram == null) return;
        final parsed = parseBindingResponse(datagram.data, txId);
        if (parsed != null && !completer.isCompleted) {
          completer.complete(parsed);
        }
      });

      socket.send(packet, target, port);

      try {
        return await completer.future.timeout(timeout, onTimeout: () => null);
      } finally {
        await sub.cancel();
      }
    } catch (_) {
      return null;
    }
  }

  /// Builds an RFC 5389/5780 STUN Binding Request with [transactionId].
  static Uint8List buildBindingRequest(
    Uint8List transactionId, {
    bool changeIp = false,
    bool changePort = false,
  }) {
    if (transactionId.length != 12) {
      throw ArgumentError('STUN transactionId must be 12 bytes.');
    }
    final hasChange = changeIp || changePort;
    final attrLen = hasChange ? 8 : 0;
    final buffer = ByteData(20 + attrLen);
    buffer.setUint16(0, _bindingRequestType, Endian.big);
    buffer.setUint16(2, attrLen, Endian.big);
    buffer.setUint32(4, _magicCookie, Endian.big);
    final bytes = buffer.buffer.asUint8List();
    bytes.setRange(8, 20, transactionId);
    if (hasChange) {
      buffer.setUint16(20, _attrChangeRequest, Endian.big);
      buffer.setUint16(22, 4, Endian.big);
      final flags = (changeIp ? 0x04 : 0) | (changePort ? 0x02 : 0);
      buffer.setUint32(24, flags, Endian.big);
    }
    return bytes;
  }

  /// Parses any STUN Binding Response returning `(txId, ip, port)` or `null`.
  static (Uint8List txId, String ip, int port)? parseBindingResponseAny(
    Uint8List data,
  ) {
    if (data.length < 20) return null;
    final view = ByteData.sublistView(data);
    final msgType = view.getUint16(0, Endian.big);
    final cookie = view.getUint32(4, Endian.big);
    if (msgType != _bindingSuccessType || cookie != _magicCookie) {
      return null;
    }
    final txId = Uint8List.fromList(data.sublist(8, 20));
    final parsed = parseBindingResponse(data, txId);
    if (parsed == null) return null;
    return (txId, parsed.$1, parsed.$2);
  }

  /// Parses an RFC 5389 STUN Binding Response matching [expectedTxId].
  static (String ip, int port)? parseBindingResponse(
    Uint8List data,
    Uint8List expectedTxId,
  ) {
    if (data.length < 20) return null;
    final view = ByteData.sublistView(data);
    final msgType = view.getUint16(0, Endian.big);
    final msgLength = view.getUint16(2, Endian.big);
    final cookie = view.getUint32(4, Endian.big);

    if (msgType != _bindingSuccessType || cookie != _magicCookie) {
      return null;
    }
    if (expectedTxId.length != 12) return null;
    for (var i = 0; i < 12; i++) {
      if (data[8 + i] != expectedTxId[i]) return null;
    }

    final limit = min(data.length, 20 + msgLength);
    var offset = 20;
    (String, int)? fallbackMapped;

    while (offset + 4 <= limit) {
      final attrType = view.getUint16(offset, Endian.big);
      final attrLen = view.getUint16(offset + 2, Endian.big);
      final valueStart = offset + 4;
      final valueEnd = valueStart + attrLen;
      if (valueEnd > limit) break;

      if (attrType == _attrXorMappedAddress) {
        final parsed = _parseAddressAttr(data, valueStart, attrLen, xor: true);
        if (parsed != null) return parsed;
      } else if (attrType == _attrMappedAddress) {
        fallbackMapped ??= _parseAddressAttr(
          data,
          valueStart,
          attrLen,
          xor: false,
        );
      }

      // Attributes are padded to 4-byte boundaries in RFC 5389.
      final paddedLen = (attrLen + 3) & ~3;
      offset = valueStart + paddedLen;
    }

    return fallbackMapped;
  }

  static (String ip, int port)? _parseAddressAttr(
    Uint8List data,
    int start,
    int length, {
    required bool xor,
  }) {
    if (length < 8) return null;
    final family = data[start + 1];
    final view = ByteData.sublistView(data);
    var port = view.getUint16(start + 2, Endian.big);
    if (xor) {
      port ^= (_magicCookie >> 16) & 0xFFFF;
    }

    if (family == 0x01 && length >= 8) {
      final rawAddr = view.getUint32(start + 4, Endian.big);
      final addr = xor ? (rawAddr ^ _magicCookie) : rawAddr;
      final b0 = (addr >> 24) & 0xFF;
      final b1 = (addr >> 16) & 0xFF;
      final b2 = (addr >> 8) & 0xFF;
      final b3 = addr & 0xFF;
      return ('$b0.$b1.$b2.$b3', port);
    }

    if (family == 0x02 && length >= 20) {
      final bytes = Uint8List.fromList(data.sublist(start + 4, start + 20));
      if (xor) {
        for (var i = 0; i < 4; i++) {
          bytes[i] ^= data[4 + i];
        }
        for (var i = 4; i < 16; i++) {
          bytes[i] ^= data[4 + i];
        }
      }
      final ipv6 = InternetAddress.fromRawAddress(bytes).address;
      return (ipv6, port);
    }

    return null;
  }

  static Uint8List _randomTransactionId() {
    final random = Random.secure();
    return Uint8List.fromList(
      List<int>.generate(12, (_) => random.nextInt(256)),
    );
  }
}
