import Foundation

/// Blocks the internet while a dropped VPN is being rebuilt, so nothing leaks around it.
///
/// The gap is the whole point. When the network drops and comes back, the tunnel is still being
/// rebuilt, and for those seconds (or minutes, through a retry countdown) every app's traffic goes
/// straight out over the plain network under the user's real address. The block is a packet
/// filter (`pf`) ruleset in an anchor of its own, loaded only for that gap and flushed the moment
/// the tunnel is back or the user turns blocking off.
///
/// It is not per app: macOS only filters by app through a Network Extension, which needs an Apple
/// entitlement. pf filters by address, which is enough to let the reconnect itself through.
public enum KillSwitch {

    // MARK: - When

    /// Whether the internet should be blocked right now.
    ///
    /// `hadTunnel` is true once a tunnel came up this launch, or once the user asked to connect
    /// and the gateway could not be reached, and stays true until the user disconnects. So a
    /// first connect that is simply working through its steps never blocks anything, while one
    /// switched on over a dead network blocks until the tunnel is up, as a drop would.
    /// Blocking covers the reconnect gap and a reconnect that gave up (`failed`), because giving up
    /// is not the user agreeing to go out unprotected.
    ///
    /// `isBlocking` is whether the block is already wanted, and once it is, the phases alone never
    /// end it short of a tunnel: Try Again, a sign-in that gave up and a dismissed error all keep
    /// it. Switching the VPN off by hand does end it, by clearing `isBlocking` before it gets here,
    /// because that is the user saying they want the internet back without the VPN. Switching back
    /// on within seconds counts as a recovery and blocks again. Disconnecting a working tunnel
    /// never blocks. The Settings switch arrives here as `enabled: false`.
    public static func shouldBlock(
        enabled: Bool, hadTunnel: Bool, isBlocking: Bool, state: State
    ) -> Bool {
        guard enabled else { return false }
        switch state {
        case .connected: return false
        case .idle, .settling: return isBlocking
        case .reconnecting, .failed: return hadTunnel || isBlocking
        }
    }

    /// The controller's phase, reduced to what the kill switch cares about.
    public enum State: Equatable, Sendable {
        case idle
        /// Connected, but the routes are not in the tunnel yet. A block that is up stays up until
        /// they are, or the first packets go out beside the VPN instead of through it.
        case settling
        case connected
        /// Any working state after a tunnel existed: openconnect retrying, a queued retry, or one
        /// of the four connect steps.
        case reconnecting
        case failed
    }

    // MARK: - What

    /// Ours alone. macOS's `/etc/pf.conf` evaluates every anchor under `com.apple/`, so loading
    /// into a child of it needs no edit to the system file, and flushing it touches nothing else.
    public static let anchor = "com.apple/autoconnect"
    public static let pfctl = "/sbin/pfctl"

    /// Local and link-local destinations stay reachable: a printer or a router's admin page is
    /// not the internet, and IPv6 needs `fe80::/10` and `ff00::/8` just to find its router.
    static let localNetworks4 = [
        "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16",
        "224.0.0.0/4", "255.255.255.255",
    ]
    static let localNetworks6 = ["fe80::/10", "fc00::/7", "ff00::/8"]

    /// The ruleset. Outbound only, and `quick`, so the first match decides.
    ///
    /// What still gets out: loopback, DHCP (or the network can never come back), DNS (or the
    /// gateway cannot be found), the local network, and `allowed`: the gateway and the sign-in
    /// pages, which the reconnect itself has to reach. Everything else is refused.
    ///
    /// Refused (`return`), never silently dropped. A dropped connection attempt stays alive and
    /// keeps retrying from the Wi-Fi address it started on, so the retry after the block lifted
    /// completed beside the VPN and showed the user's real address. A refused one ends there, and
    /// the app's next attempt goes through the tunnel.
    ///
    /// Loopback passes both ways with `no state`. Outbound with state left localhost timing out
    /// while the block was up (a Vite dev server on 2026-12-20), because pf tracks a loopback
    /// connection as it leaves and arrives on the same interface and dropped part of it.
    public static func ruleset(allowing allowed: [String]) -> String {
        var lines = [
            "pass quick on lo0 all no state",
            "pass out quick inet proto udp from any port 68 to any port 67",
            "pass out quick proto { tcp udp } from any to any port 53",
            "pass out quick inet from any to { \(localNetworks4.joined(separator: ", ")) }",
            "pass out quick inet6 from any to { \(localNetworks6.joined(separator: ", ")) }",
        ]

        let addresses = sanitizedAddresses(allowed)
        let v4 = addresses.filter { !$0.contains(":") }
        let v6 = addresses.filter { $0.contains(":") }
        if !v4.isEmpty {
            lines.append("pass out quick inet from any to { \(v4.joined(separator: ", ")) }")
        }
        if !v6.isEmpty {
            lines.append("pass out quick inet6 from any to { \(v6.joined(separator: ", ")) }")
        }

        lines.append("block return out quick all")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Only literal IP addresses reach the ruleset. A host name would make pf resolve it at load
    /// time, under root, and anything else could be pf syntax smuggled in from a web page's host.
    static func sanitizedAddresses(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.compactMap { raw in
            let value = raw.trimmingCharacters(in: .whitespaces)
            guard isIPAddress(value), seen.insert(value).inserted else { return nil }
            return value
        }
    }

    static func isIPAddress(_ value: String) -> Bool {
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, value, &v4) == 1 || inet_pton(AF_INET6, value, &v6) == 1
    }

    // MARK: - How

    /// Every command the app runs, each exactly as the sudo rule names it, so the rule cannot
    /// cover something the app does not run or miss something it does.
    public static let loadArguments = ["-a", anchor, "-f", "-"]
    public static let flushArguments = ["-a", anchor, "-F", "all"]
    /// Takes a reference on pf being enabled, rather than switching it on for everyone: `-X`
    /// gives it back, and pf goes off again only if nothing else holds one.
    public static let enableArguments = ["-E"]
    public static func releaseArguments(token: String) -> [String] { ["-X", token] }

    /// What the sudo rule adds for the kill switch. `-X *` because the token is only known at run
    /// time; it lets nothing through that the openconnect entry in the same rule does not already.
    public static var sudoersCommands: [String] {
        [
            ([pfctl] + loadArguments).joined(separator: " "),
            ([pfctl] + flushArguments).joined(separator: " "),
            ([pfctl] + enableArguments).joined(separator: " "),
            "\(pfctl) -X *",
        ]
    }

    /// `pfctl -E` prints "Token : 1234567890" among its other output.
    public static func enableToken(from output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  parts[0].trimmingCharacters(in: .whitespaces) == "Token"
            else { continue }
            let token = parts[1].trimmingCharacters(in: .whitespaces)
            if !token.isEmpty, token.allSatisfy(\.isNumber) { return token }
        }
        return nil
    }

    // MARK: - Sign-in hosts

    /// The reconnect has to sign in again, and the sign-in page lives on hosts nothing else names.
    /// So every host the last sign-ins loaded from is remembered and let through, merged rather
    /// than replaced, because a remembered browser skips pages (MFA, account picker) a fresh one
    /// needs. Capped so a page that pulls from a long tail of CDNs cannot grow it without limit.
    public static func mergeSignInHosts(_ known: [String], _ seen: some Sequence<String>) -> [String] {
        var merged = known
        for host in seen {
            let host = host.lowercased()
            guard isHostName(host), !merged.contains(host) else { continue }
            merged.append(host)
        }
        return Array(merged.suffix(maxSignInHosts))
    }

    public static let maxSignInHosts = 40

    static func isHostName(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 253
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
            && value.contains(".")
    }
}
