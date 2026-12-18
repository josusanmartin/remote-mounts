import AppKit
import Foundation

/// A device on the user's Tailnet, parsed from `tailscale status --json`.
struct TailscalePeer: Identifiable, Hashable, Sendable {
    let id: String
    let hostName: String
    let dnsName: String
    let shortName: String
    let ipv4: String?
    let os: String
    let online: Bool
    let active: Bool
    let curAddr: String?
    let relay: String?
    let lastSeen: Date?
    let sshEnabled: Bool

    var displayName: String {
        let trimmed = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? shortName : trimmed
    }

    var isLinuxServer: Bool {
        let lower = os.lowercased()
        return lower == "linux" || lower == "freebsd" || lower == "openbsd"
    }

    var isDesktopOrMobile: Bool {
        let lower = os.lowercased()
        return lower == "macos" || lower == "ios" || lower == "android" || lower == "windows"
    }

    var isDirect: Bool {
        if let curAddr, !curAddr.isEmpty { return true }
        return false
    }

    var connectionSummary: String {
        if !online { return "Offline" }
        if isDirect { return "Direct" }
        if let relay, !relay.isEmpty, active { return "Relay (\(relay))" }
        return "Online"
    }

    var symbolName: String {
        switch os.lowercased() {
        case "linux", "freebsd", "openbsd": return "server.rack"
        case "macos", "windows": return "laptopcomputer"
        case "ios", "android": return "iphone"
        default: return "network"
        }
    }

    /// The best address to reach this peer over Tailnet (IPv4 preferred for fast, DNS-independent SSH).
    var tailnetAddress: String {
        ipv4 ?? (dnsName.isEmpty ? shortName : dnsName)
    }

    /// Target name for `tailscale file cp <files> <target>:`.
    var taildropTarget: String {
        shortName.isEmpty ? (ipv4 ?? hostName) : shortName
    }
}

/// Low-level Tailscale CLI helpers (nonisolated, safe to call from background threads).
enum TailscaleCLI {
    static var binaryPath: String? {
        [
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/usr/local/bin/tailscale",
            "/opt/homebrew/bin/tailscale",
            "/usr/bin/tailscale",
        ].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// True if `host` is in Tailscale's CGNAT range (100.64.0.0/10) or a MagicDNS `.ts.net` name.
    static func isTailnetAddress(_ host: String) -> Bool {
        let clean = stripUser(host).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if clean.hasSuffix(".ts.net") { return true }
        let parts = clean.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        return parts[0] == 100 && (64...127).contains(parts[1])
    }

    static func stripUser(_ host: String) -> String {
        if let at = host.lastIndex(of: "@") {
            return String(host[host.index(after: at)...])
        }
        return host
    }

    struct Snapshot: Sendable {
        var installed: Bool
        var backendState: String
        var magicDNSSuffix: String?
        var selfPeer: TailscalePeer?
        var peers: [TailscalePeer]
        var error: String?
    }

    static func fetchStatus() -> Snapshot {
        guard let bin = binaryPath else {
            return Snapshot(installed: false, backendState: "NotInstalled", magicDNSSuffix: nil,
                            selfPeer: nil, peers: [], error: "Tailscale isn't installed")
        }
        let (code, out) = System.run(bin, ["status", "--json"], timeout: 6)
        guard code == 0, let data = out.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
            return Snapshot(installed: true, backendState: "Unavailable", magicDNSSuffix: nil,
                            selfPeer: nil, peers: [],
                            error: trimmed.isEmpty ? "Tailscale isn't running" : String(trimmed.prefix(140)))
        }

        let backendState = json["BackendState"] as? String ?? "Unknown"
        let suffix = (json["MagicDNSSuffix"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let selfPeer = (json["Self"] as? [String: Any]).flatMap(parsePeer)

        var peers: [TailscalePeer] = []
        if let peerMap = json["Peer"] as? [String: [String: Any]] {
            for (_, raw) in peerMap {
                if let peer = parsePeer(raw) { peers.append(peer) }
            }
        }
        peers.sort { a, b in
            if a.online != b.online { return a.online && !b.online }
            if a.isLinuxServer != b.isLinuxServer { return a.isLinuxServer && !b.isLinuxServer }
            return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
        }
        return Snapshot(installed: true, backendState: backendState, magicDNSSuffix: suffix,
                        selfPeer: selfPeer, peers: peers, error: nil)
    }

    private static func parsePeer(_ raw: [String: Any]) -> TailscalePeer? {
        let hostName = raw["HostName"] as? String ?? ""
        let rawDNS = raw["DNSName"] as? String ?? ""
        let dnsName = rawDNS.hasSuffix(".") ? String(rawDNS.dropLast()) : rawDNS
        let shortName = dnsName.split(separator: ".").first.map(String.init) ?? hostName
        let ips = raw["TailscaleIPs"] as? [String] ?? []
        let ipv4 = ips.first { !$0.contains(":") }
        let id = (raw["ID"] as? String) ?? ipv4 ?? dnsName
        guard !id.isEmpty else { return nil }
        let os = raw["OS"] as? String ?? ""
        let online = raw["Online"] as? Bool ?? false
        let active = raw["Active"] as? Bool ?? false
        let curAddr = (raw["CurAddr"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let relay = (raw["Relay"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let sshEnabled = (raw["SSHHostKeys"] as? [String])?.isEmpty == false

        var lastSeen: Date?
        if let ls = raw["LastSeen"] as? String, !ls.hasPrefix("0001-") {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            lastSeen = f.date(from: ls) ?? ISO8601DateFormatter().date(from: ls)
        }

        return TailscalePeer(
            id: id,
            hostName: hostName,
            dnsName: dnsName,
            shortName: shortName,
            ipv4: ipv4,
            os: os,
            online: online,
            active: active,
            curAddr: curAddr,
            relay: relay,
            lastSeen: lastSeen,
            sshEnabled: sshEnabled
        )
    }
}

/// Polls Tailscale status and bridges Tailnet peers with ~/.ssh/config and Remote Mounts.
@MainActor
final class TailscaleManager: ObservableObject {
    static let shared = TailscaleManager()

    @Published private(set) var installed = TailscaleCLI.binaryPath != nil
    @Published private(set) var backendState = "Unknown"
    @Published private(set) var magicDNSSuffix: String?
    @Published private(set) var selfPeer: TailscalePeer?
    @Published private(set) var peers: [TailscalePeer] = []
    @Published private(set) var lastError: String?
    @Published private(set) var sshHosts: [SSHHost] = System.sshHosts()

    private var timer: Timer?
    private var refreshing = false
    private var wasRunning = false

    var isRunning: Bool { backendState == "Running" }
    var onlinePeerCount: Int { peers.filter(\.online).count }
    var serverPeers: [TailscalePeer] { peers.filter(\.isLinuxServer) }
    var taildropOnlyPeers: [TailscalePeer] { peers.filter { !$0.isLinuxServer } }

    /// Thread-safe snapshot for background SSH/rclone argument resolution.
    nonisolated static let routing = TailnetRoutingCache()

    private init() {
        Self.routing.update(peers: [], sshHosts: sshHosts)
        refresh()
        let t = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        DispatchQueue.global(qos: .utility).async {
            let snap = TailscaleCLI.fetchStatus()
            let hosts = System.sshHosts()
            Task { @MainActor in
                self.refreshing = false
                let previouslyRunning = self.wasRunning
                self.installed = snap.installed
                self.backendState = snap.backendState
                self.magicDNSSuffix = snap.magicDNSSuffix
                self.selfPeer = snap.selfPeer
                self.peers = snap.peers
                self.lastError = snap.error
                self.sshHosts = hosts
                Self.routing.update(peers: snap.peers, sshHosts: hosts)
                let nowRunning = snap.backendState == "Running"
                self.wasRunning = nowRunning
                if nowRunning && !previouslyRunning {
                    MountManager.shared.retryFailedNow()
                }
            }
        }
    }

    func openTailscaleApp() {
        let appURL = URL(fileURLWithPath: "/Applications/Tailscale.app")
        if FileManager.default.fileExists(atPath: appURL.path) {
            NSWorkspace.shared.open(appURL)
        }
    }

    /// Finds the Tailnet peer corresponding to an SSH host alias, IP, or user@host.
    nonisolated func peer(forHost host: String) -> TailscalePeer? {
        Self.routing.peer(forHost: host)
    }

    /// Finds an ~/.ssh/config alias matching this Tailnet peer (by Tailscale IP or name).
    func sshHost(for peer: TailscalePeer) -> SSHHost? {
        TailnetRoutingCache.matchSSHHost(for: peer, in: sshHosts)
    }

    /// Preferred SSH host target when adding or connecting to a Tailnet peer.
    /// Uses an existing ~/.ssh/config alias when available so custom user/keys/HostKeyAlias are preserved.
    func preferredSSHTarget(for peer: TailscalePeer, fallbackUser: String? = nil) -> String {
        if let existing = sshHost(for: peer) {
            return existing.alias
        }
        let user = fallbackUser ?? savedUser(for: peer) ?? NSUserName()
        let addr = peer.dnsName.isEmpty ? peer.tailnetAddress : peer.dnsName
        return user.isEmpty ? addr : "\(user)@\(addr)"
    }

    /// Returns extra `-o HostName=<tailscaleIP>` options when `useTailnet` is true and the SSH host
    /// would otherwise connect over a public IP instead of its Tailnet IP.
    nonisolated func sshRoutingOptions(forHost host: String, useTailnet: Bool) -> [String] {
        Self.routing.sshRoutingOptions(forHost: host, useTailnet: useTailnet)
    }

    /// Whether `host` is currently routed over Tailnet (either directly via 100.x/.ts.net or matched to a peer).
    func isRoutedViaTailnet(_ host: String, useTailnet: Bool) -> Bool {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if TailscaleCLI.isTailnetAddress(trimmed) { return true }
        if let cfg = sshHosts.first(where: { $0.alias == trimmed }),
           let hn = cfg.hostName, TailscaleCLI.isTailnetAddress(hn) {
            return true
        }
        return useTailnet && peer(forHost: trimmed) != nil
    }

    // MARK: - Remembered SSH usernames for peers not in ~/.ssh/config

    private static let peerUsersKey = "tailnetPeerUsers"

    func savedUser(for peer: TailscalePeer) -> String? {
        let map = UserDefaults.standard.dictionary(forKey: Self.peerUsersKey) as? [String: String] ?? [:]
        return map[peer.shortName.lowercased()]
    }

    func saveUser(_ user: String, for peer: TailscalePeer) {
        let clean = user.trimmingCharacters(in: .whitespacesAndNewlines)
        var map = UserDefaults.standard.dictionary(forKey: Self.peerUsersKey) as? [String: String] ?? [:]
        if clean.isEmpty {
            map.removeValue(forKey: peer.shortName.lowercased())
        } else {
            map[peer.shortName.lowercased()] = clean
        }
        UserDefaults.standard.set(map, forKey: Self.peerUsersKey)
    }
}

/// Thread-safe cache of Tailnet peers and SSH hosts for nonisolated SSH/rclone command builders.
final class TailnetRoutingCache: @unchecked Sendable {
    private let lock = NSLock()
    private var peers: [TailscalePeer] = []
    private var sshHosts: [SSHHost] = []

    func update(peers: [TailscalePeer], sshHosts: [SSHHost]) {
        lock.withLock {
            self.peers = peers
            self.sshHosts = sshHosts
        }
    }

    func peer(forHost host: String) -> TailscalePeer? {
        let (peers, hosts) = lock.withLock { (self.peers, self.sshHosts) }
        return Self.matchPeer(forHost: host, peers: peers, sshHosts: hosts)
    }

    func sshRoutingOptions(forHost host: String, useTailnet: Bool) -> [String] {
        guard useTailnet else { return [] }
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if TailscaleCLI.isTailnetAddress(trimmed) { return [] }

        let (peers, hosts) = lock.withLock { (self.peers, self.sshHosts) }
        if let cfg = hosts.first(where: { $0.alias == trimmed }) {
            if let hn = cfg.hostName, TailscaleCLI.isTailnetAddress(hn) {
                return []
            }
            if let peer = Self.matchPeer(forHost: trimmed, peers: peers, sshHosts: hosts), let ip = peer.ipv4 {
                return ["-o", "HostName=\(ip)"]
            }
            return []
        }

        if let peer = Self.matchPeer(forHost: trimmed, peers: peers, sshHosts: hosts), let ip = peer.ipv4 {
            return ["-o", "HostName=\(ip)"]
        }
        return []
    }

    static func matchPeer(forHost host: String, peers: [TailscalePeer], sshHosts: [SSHHost]) -> TailscalePeer? {
        let raw = TailscaleCLI.stripUser(host.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !raw.isEmpty else { return nil }

        let resolvedHostName = sshHosts.first(where: { $0.alias == raw })?.hostName
        let candidates = [resolvedHostName, raw].compactMap {
            $0?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }

        for candidate in candidates {
            if let exact = peers.first(where: {
                $0.ipv4 == candidate
                    || $0.dnsName.lowercased() == candidate
                    || $0.shortName.lowercased() == candidate
                    || $0.hostName.lowercased() == candidate
            }) {
                return exact
            }
        }
        return nil
    }

    static func matchSSHHost(for peer: TailscalePeer, in sshHosts: [SSHHost]) -> SSHHost? {
        if let ip = peer.ipv4,
           let byIP = sshHosts.first(where: { $0.hostName == ip }) {
            return byIP
        }
        if !peer.dnsName.isEmpty,
           let byDNS = sshHosts.first(where: { $0.hostName?.lowercased() == peer.dnsName.lowercased() }) {
            return byDNS
        }
        let short = peer.shortName.lowercased()
        let name = peer.hostName.lowercased()
        return sshHosts.first {
            let a = $0.alias.lowercased()
            return a == short || a == name
        }
    }
}
