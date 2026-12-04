import Foundation
import AutoConnectCore

/// Puts the internet block up and takes it down, off the main thread, through `pfctl` run with
/// sudo (the rule the one-time setup installed).
final class KillSwitchController: @unchecked Sendable {
    private let queue = DispatchQueue(label: "autoconnect.killswitch")

    /// Saved, so a block left by a crash is found and lifted at the next launch: without that the
    /// machine has no internet until a reboot, and nothing running that knows why.
    private var engaged: Bool {
        get { UserDefaults.standard.bool(forKey: Self.engagedKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.engagedKey) }
    }
    /// pf's enable reference, handed back by `pfctl -E` and given back with `-X`, so pf turns off
    /// again afterwards unless something else also wants it on.
    private var token: String? {
        get { UserDefaults.standard.string(forKey: Self.tokenKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.tokenKey) }
    }
    private static let engagedKey = "autoconnect.killSwitch.engaged"
    private static let tokenKey = "autoconnect.killSwitch.pfToken"

    init() {
        if engaged {
            DiagnosticLog.write("kill switch: lifting a block left by the last launch")
            queue.async { [self] in _ = restore() }
        }
    }

    /// Addresses learned from the last lookups, kept across launches. The block goes up with these
    /// at once; it cannot wait for DNS, because the moment it is needed is the moment the network
    /// has gone, and a lookup then hangs for the resolver's whole timeout. In the first live test
    /// that put the block up a full minute after the drop.
    private var known: [String] {
        get { UserDefaults.standard.stringArray(forKey: Self.knownKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: Self.knownKey) }
    }
    private static let knownKey = "autoconnect.killSwitch.addresses"

    /// Looks the hosts up while the network is healthy, so the next drop finds them ready.
    func prepare(hosts: [String]) {
        queue.async { [self] in
            let found = Self.resolve(hosts, within: 4)
            if !found.isEmpty { known = Self.merged(known, found) }
        }
    }

    func engage(hosts: [String], completion: @escaping @MainActor (Bool) -> Void) {
        queue.async { [self] in
            // First, block with what is already known: literal hosts (a gateway typed as an IP)
            // and the addresses from earlier lookups. No DNS on this path.
            let immediate = Self.merged(known, hosts.filter(KillSwitchAddress.isLiteral))
            let blocked = protect(immediate)
            Task { @MainActor in completion(blocked) }

            // Then refresh: a sign-in host may have moved since it was looked up. Bounded, so a
            // dead resolver costs a few seconds here and nothing on the block itself.
            let found = Self.resolve(hosts, within: 4)
            let refreshed = Self.merged(immediate, found)
            guard blocked, refreshed != immediate else { return }
            known = Self.merged(known, found)
            _ = protect(refreshed)
        }
    }

    private func protect(_ addresses: [String]) -> Bool {
        let allowed = Array(addresses.prefix(192))
        let rules = KillSwitch.ruleset(allowing: allowed)
        guard Self.pfctl(KillSwitch.loadArguments, input: Data(rules.utf8))?.status == 0 else {
            DiagnosticLog.write("kill switch: could not load the block (is the one-time setup done?)")
            return false
        }
        engaged = true

        // A ruleset does nothing while pf itself is off, which it is by default.
        if token == nil {
            let enabled = Self.pfctl(KillSwitch.enableArguments)
            guard let found = enabled?.text.flatMap(KillSwitch.enableToken(from:)) else {
                DiagnosticLog.write("kill switch: pf did not turn on")
                _ = restore()
                return false
            }
            token = found
        }
        DiagnosticLog.write("kill switch: internet blocked, \(allowed.count) addresses let through")
        return true
    }

    private static func pfctl(_ arguments: [String], input: Data? = nil) -> BoundedProcess.Result? {
        BoundedProcess.run(
            "/usr/bin/sudo",
            ["-n", KillSwitch.pfctl] + arguments,
            capture: .standardOutputAndError,
            input: input
        )
    }

    private static func merged(_ a: [String], _ b: [String]) -> [String] {
        Array(Set(a).union(b)).sorted().suffix(192).map { $0 }
    }

    func release(completion: @escaping @MainActor (Bool) -> Void) {
        queue.async { [self] in
            let restored = restore()
            Task { @MainActor in completion(restored) }
        }
    }

    func releaseNow() {
        queue.sync { _ = restore() }
    }

    @discardableResult
    private func restore() -> Bool {
        guard engaged || token != nil else { return true }
        guard Self.pfctl(KillSwitch.flushArguments)?.status == 0 else {
            DiagnosticLog.write("kill switch: could not clear the block")
            return false
        }
        if let token { _ = Self.pfctl(KillSwitch.releaseArguments(token: token)) }
        token = nil
        engaged = false
        DiagnosticLog.write("kill switch: internet unblocked")
        return true
    }

    /// Every address each host has right now. A failed lookup just contributes nothing: the
    /// block still goes up, and a sign-in page that cannot load is better than a leak.
    /// All hosts at once, each on its own thread, and whatever has answered by the deadline is
    /// the result. getaddrinfo has no timeout of its own.
    private static func resolve(_ hosts: [String], within seconds: TimeInterval) -> [String] {
        let lock = NSLock()
        var addresses: [String] = []
        let group = DispatchGroup()
        for host in hosts {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                let found = resolve(host)
                lock.withLock { addresses += found }
                group.leave()
            }
        }
        _ = group.wait(timeout: .now() + seconds)
        return lock.withLock { addresses }
    }

    private static func resolve(_ host: String) -> [String] {
        if KillSwitchAddress.isLiteral(host) { return [host] }
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0 else { return [] }
        defer { freeaddrinfo(result) }

        var addresses: [String] = []
        var cursor = result
        while let info = cursor {
            if let address = KillSwitchAddress.string(info.pointee.ai_addr) {
                addresses.append(address)
            }
            cursor = info.pointee.ai_next
        }
        return addresses
    }
}

private enum KillSwitchAddress {
    static func isLiteral(_ value: String) -> Bool {
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, value, &v4) == 1 || inet_pton(AF_INET6, value, &v6) == 1
    }

    static func string(_ address: UnsafeMutablePointer<sockaddr>?) -> String? {
        guard let address else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let length = socklen_t(address.pointee.sa_len)
        guard getnameinfo(address, length, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0
        else { return nil }
        // A scoped IPv6 address ("fe80::1%en0") is not valid in a pf address list.
        return String(cString: buffer).split(separator: "%").first.map(String.init)
    }
}
