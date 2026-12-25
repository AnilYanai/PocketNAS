# AnyLAN: Zero-Server P2P Virtual LAN, Supernode & Extensions Concept

## 1. Goal & Product Vision

Build a **cross-platform peer-to-peer virtual network app (AnyLAN)** (Linux, Android, iOS, macOS, Windows) with **zero paid/cloud infrastructure**, where:

1. **Every app instance is equal** — any device can act as a **Host**, a **Client**, or a **Supernode**.
2. **Connection feels effortless ("1-step connect")** — paste one link, enter a room code, or scan a QR code; no clunky manual back-and-forth SDP copy-paste when a reachable node exists.
3. **Shortest route wins automatically** — if peers share local Wi-Fi, traffic stays on LAN (~1 ms); if across the internet, peers punch through NAT directly via UDP; if blocked by strict CGNAT, a trusted peer's node bridges them.
4. **Local-network experience via Extensions** — once two devices are connected, the AnyLAN P2P link behaves like a local virtual network hosting pluggable extensions (**PocketNAS**, **Watch Party**, **Local Port Bridge**, etc.).

---

## 2. The Problem Being Solved (NAT & CGNAT Reality)

Connecting peers without a central server runs into how home routers and mobile carriers handle **NAT (Network Address Translation)**:

| Network Condition | Inbound Allowed? | Direct P2P Possibility |
| :--- | :--- | :--- |
| **Same Wi-Fi / LAN** | Yes | Direct via private IP (e.g. `192.168.1.2`) |
| **Global IPv6** | Usually yes (if firewall allows) | Direct without NAT translation |
| **Home Wi-Fi with UPnP / NAT-PMP** | Yes (app opens port automatically) | **1-step inbound works from anywhere, including CGNAT clients** |
| **Full-Cone NAT** *(rare)* | Yes (while UDP socket stays alive) | Any peer can send to the STUN-mapped public `IP:port` |
| **Port-Restricted Cone NAT** *(most home Wi-Fi)* | Only after sending outbound to peer's IP | Requires **two-way simultaneous UDP hole punching** |
| **Symmetric CGNAT** *(common on 4G/5G)* | No (port changes per destination) | Direct UDP fails when **both** peers are on symmetric CGNAT; needs a relay |

### The Core Insight: Peer-Hosted Supernode
When two friends (`Friend A` and `Friend B`) are both behind restrictive mobile CGNAT, they cannot reach each other directly and standard WebRTC would require a paid cloud **TURN** server.

**AnyLAN solution:** A third friend (`You`) on reliable home Wi-Fi (with UPnP, IPv6, or Full-Cone NAT) enables **Supernode Mode** in the background while doing other work:
* `Friend A` and `Friend B` both connect **outbound** to `You` (which CGNAT allows).
* Your device acts as the **room coordinator** (introducing A and B so they attempt direct LAN/UDP hole punching first) and **fallback relay** (forwarding traffic `A <-> You <-> B` only if direct P2P fails).

---

## 3. End-to-End Connection Flow

```
  [HOST / SUPERNODE]                                        [CLIENT(S)]
          │                                                       │
          ├─ 1. Network Probe (~300ms)                            │
          │     • Local LAN IPv4 + IPv6                           │
          │     • UPnP / NAT-PMP auto port mapping                │
          │     • STUN query -> Public IP:port & NAT Type         │
          │     • Show reachability badge + 1 share link/QR       │
          │                                                       │
          ├────────────── 2. 1-Step Link / QR Share ─────────────►│
          │                                                       ├─ Gather Client paths
          │◄─────────── Outbound Connect + Candidate Swap ────────┤  (LAN + STUN Public)
          │                                                       │
          ├─ 3. Shortest-Route Race ─────────────────────────────►│
          │     1st choice: Same-LAN Direct                       │
          │     2nd choice: IPv6 Direct                           │
          │     3rd choice: STUN UDP Hole Punch (A <-> B)         │
          │     Fallback:   Supernode Relay (A <-> Host <-> B)    │
          │                                                       │
          └═════════ 4. Encrypted P2P Virtual Link ═══════════════╡
                      Multiplexed Extensions run inside:
                      [ext:nas]  [ext:sync]  [ext:port-bridge]
```

---

## 4. Two-Layer Architecture

### Layer 1: Core P2P Transport & Mesh
Responsible only for **discovery, NAT traversal, security, and multiplexed streams**:
* **Candidate Discovery:** Enumerates LAN interfaces, UPnP/NAT-PMP mappings, IPv6, and STUN-mapped public UDP endpoints (`srflx`).
* **Signaling / Supernode Broker:** Exchanges peer endpoints and public keys (via direct LAN/UPnP/Supernode connection, or optional 2-step pairing when no UPnP/Supernode exists).
* **Shortest-Route Selector:** Probes candidate paths and promotes the lowest-latency direct path (LAN > IPv6 > Direct UDP > Supernode Relay).
* **Stream Multiplexing:** Splits one encrypted tunnel into prioritized channels so bulk file transfers do not stall real-time control packets (like play/pause sync).

### Layer 2: Pluggable Extensions
Each feature registers as an independent extension on top of the transport layer:

1. **File NAS Extension** *(core logic already exists in `FileHandler`)*
   * Browse folders, search files, stream media with HTTP 206 byte ranges, and download directly to disk.
2. **Watch-Party Sync Extension** *(core logic already exists in `SyncHub`)*
   * Real-time play/pause/seek state synchronization with drift correction and Host-Only vs. Everyone control modes.
3. **Local Port Bridge Extension** *(planned)*
   * Exposes a local TCP/HTTP port from the Host onto the Client's `127.0.0.1:<port>` over the P2P tunnel.
   * Lets any local service running on a desktop (web apps, media servers, game servers, or standalone Java/Spring Boot backends like `broadcast-server`) work on mobile/remote peers as if they were on the same Wi-Fi—without VPN drivers or embedding foreign runtimes inside Flutter.

---

## 5. Current Baseline vs. Phased Roadmap

### Current Baseline in Repo
* **Host Mode (`HostDashboard` + `NasServer`):** Embedded Shelf HTTP + WebSocket server, folder/file sharing, token + PIN auth, QR/share link generation, LAN IPv4/IPv6 detection, optional manual tunnel URL.
* **Client Mode (`ClientDashboard` + `NasClient`):** Paste guest link, authenticate, browse shared directories, preview images/text, copy direct stream links, and stream downloads to disk.
* **Shell (`HomeShell`):** Bottom navigation keeping Host and Client mounted simultaneously.

### Phased Next Steps (YAGNI-Aligned)
* **Phase 1 — Network Probe & UPnP/STUN Visibility:**
  * Add a STUN client + NAT-type detector + UPnP/NAT-PMP port mapper in `NetworkService`.
  * Display honest reachability status on the Host card (*LAN Only*, *UPnP/IPv6 Internet Ready*, *CGNAT / 2-Way Required*) and expose public endpoints alongside LAN endpoints.
* **Phase 2 — P2P Transport + Shortest-Route Probing (WebRTC ICE / DataChannel):**
  * Add a P2P transport abstraction supporting direct LAN, STUN UDP hole punching, and Supernode-brokered signaling between peers.
  * Automatically pick the shortest working path (`LAN -> Direct UDP -> Supernode Relay`).
* **Phase 3 — Extension Registry & Local Port Bridge:**
  * Refactor `FileHandler` and `SyncHub` behind a clean extension interface (`ExtensionChannel`), and add the **Local Port Bridge** extension (`127.0.0.1` loopback tunnel).

---

## 6. Honest Trade-Offs & Limitations

* **No magic around double-symmetric CGNAT without a reachable node:** If *every* participant is behind strict symmetric CGNAT and nobody has UPnP/IPv6/Port-Forwarding, direct zero-server UDP hole punching cannot connect them. At least one reachable peer (Supernode) or external relay is physically required.
* **Mobile OS background limits:** A desktop machine (Linux/Windows/macOS) makes a far better Supernode than a phone, since iOS and Android aggressively sleep background network sockets when the screen locks.
* **Single-tunnel bandwidth sharing:** File downloads must be paced or separated onto low-priority streams so they do not starve real-time Watch-Party sync or Local Port Bridge latency.
