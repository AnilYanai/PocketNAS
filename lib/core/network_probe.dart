import '../services/network_service.dart';
import 'stun_client.dart';
import 'upnp_mapper.dart';

/// Overall internet reachability classification for a PocketNAS node.
enum ReachabilityTier {
  /// UPnP port mapped, global IPv6 available, or open/full-cone public endpoint.
  internetDirect,

  /// Behind NAT/CGNAT without UPnP; relies on Supernode or two-way punch.
  cgnatRelayOrTwoWay,

  /// Only local LAN addresses detected (offline or STUN unreachable).
  lanOnly,
}

/// Complete network & NAT reachability snapshot for this node.
class ReachabilityReport {
  /// Creates a [ReachabilityReport].
  const ReachabilityReport({
    required this.addresses,
    required this.stun,
    this.upnp,
    required this.tier,
  });

  final NetworkAddresses addresses;
  final StunProbeResult stun;
  final UpnpMappingResult? upnp;
  final ReachabilityTier tier;

  /// Best public IPv4 discovered via UPnP or STUN.
  String? get publicIpv4 => upnp?.externalIp ?? stun.publicIp;

  /// Short human-readable status summary shown on the Host Node dashboard.
  String get headline {
    if (upnp != null && upnp!.success) {
      return 'Internet Ready (UPnP opened port ${upnp!.externalPort})';
    }
    if (addresses.ipv6 != null) {
      return 'Direct Ready (LAN + IPv6, NAT: ${_natLabel(stun.natType)})';
    }
    if (stun.hasPublicEndpoint) {
      if (stun.natType == NatType.fullConeNat) {
        return 'Full-Cone NAT (${stun.publicIp}:${stun.publicPort}) — 1-Step UDP Ready';
      }
      return stun.natType == NatType.symmetricCgnat
          ? 'CGNAT Detected (Supernode / Relay recommended)'
          : 'NAT Detected (${_natLabel(stun.natType)}) — LAN + STUN ready';
    }
    return addresses.ipv4 != null
        ? 'Wi-Fi / LAN Only (${addresses.ipv4})'
        : 'Offline / Localhost Only';
  }

  static String _natLabel(NatType nat) {
    return switch (nat) {
      NatType.openInternet => 'Open',
      NatType.fullConeNat => 'Full-Cone NAT',
      NatType.coneNat => 'Cone NAT',
      NatType.symmetricCgnat => 'Symmetric CGNAT',
      NatType.unknown => 'Unknown',
    };
  }
}

/// Combines LAN detection, STUN NAT probing, and optional UPnP mapping.
class NetworkProbe {
  /// Creates a [NetworkProbe].
  NetworkProbe({
    NetworkService? networkService,
    StunClient? stunClient,
    UpnpMapper? upnpMapper,
  })  : _networkService = networkService ?? NetworkService(),
        _stunClient = stunClient ?? StunClient(),
        _upnpMapper = upnpMapper ?? UpnpMapper();

  final NetworkService _networkService;
  final StunClient _stunClient;
  final UpnpMapper _upnpMapper;

  /// Probes LAN addresses, STUN public IP/NAT type, and (optionally) UPnP.
  Future<ReachabilityReport> probe({
    String? externalBaseUrl,
    bool probeStun = true,
    bool attemptUpnp = false,
    int? serverPort,
  }) async {
    final addresses = await _networkService.detectAddresses(
      externalBaseUrl: externalBaseUrl,
    );

    final stun = probeStun
        ? await _stunClient.probe()
        : const StunProbeResult();

    UpnpMappingResult? upnp;
    if (attemptUpnp && addresses.ipv4 != null && serverPort != null && serverPort > 0) {
      upnp = await _upnpMapper.mapPort(
        localIp: addresses.ipv4!,
        internalPort: serverPort,
      );
    }

    final tier = _classifyTier(addresses, stun, upnp);
    return ReachabilityReport(
      addresses: addresses,
      stun: stun,
      upnp: upnp,
      tier: tier,
    );
  }

  /// Releases any UPnP mapping acquired earlier.
  Future<void> releaseUpnp(UpnpMappingResult? mapping) async {
    if (mapping == null ||
        !mapping.success ||
        mapping.controlUrl == null ||
        mapping.serviceType == null ||
        mapping.externalPort == null) {
      return;
    }
    await _upnpMapper.unmapPort(
      controlUrl: mapping.controlUrl!,
      serviceType: mapping.serviceType!,
      externalPort: mapping.externalPort!,
    );
  }

  static ReachabilityTier _classifyTier(
    NetworkAddresses addresses,
    StunProbeResult stun,
    UpnpMappingResult? upnp,
  ) {
    if ((upnp != null && upnp.success) ||
        addresses.ipv6 != null ||
        addresses.externalBaseUrl != null ||
        stun.natType == NatType.openInternet ||
        stun.natType == NatType.fullConeNat) {
      return ReachabilityTier.internetDirect;
    }
    if (stun.hasPublicEndpoint) {
      return ReachabilityTier.cgnatRelayOrTwoWay;
    }
    return ReachabilityTier.lanOnly;
  }
}
