import Foundation

/// Turns the privileged helper's OpenConnect output into tunnel state.
///
/// The privileged helper runs openconnect and sends its output to this state machine. The
/// session token goes in on stdin (`--cookie-on-stdin`) rather than as an argument, so it never
/// appears in the process list.
public final class OpenConnectRunner {

    public enum State: Equatable {
        case disconnected
        case connecting
        case connected(Tunnel)
        /// The tunnel exists but is not carrying traffic, and openconnect is retrying by itself.
        /// Distinct from `connected` so the UI never claims a working connection that is not.
        case reconnecting(Tunnel, reason: String?)
        case failed(String)

        public var isBusy: Bool {
            switch self {
            case .connecting, .reconnecting: return true
            default: return false
            }
        }

        public var tunnel: Tunnel? {
            switch self {
            case .connected(let tunnel): return tunnel
            case .reconnecting(let tunnel, _): return tunnel
            default: return nil
            }
        }
    }

    /// What the app can tell the user about a live tunnel.
    public struct Tunnel: Equatable {
        public var assignedIP: String?
        public var usingDTLS: Bool
        /// When the gateway will force a re-authentication, parsed from openconnect's own line.
        public var sessionExpiry: Date?
        /// The gateway endpoint actually reached, as `93.113.226.130:28015`. This is the closest
        /// thing to "what am I connected to": a VPN carries whole packets, so there is no
        /// per-request URL to report.
        public var gatewayEndpoint: String?
        /// Negotiated protocol version, for example `DTLS1.2` or `TLS1.2`.
        public var transport: String?
        /// Negotiated bulk cipher, for example `AES-256-CBC`.
        public var cipher: String?
        /// When the tunnel came up, for the uptime readout.
        public var connectedAt: Date?
        /// Traffic counters, refreshed by `TunnelStatsReader` while connected.
        public var stats: TunnelStats?

        /// Interface name, so stats can be sampled from the right device.
        public var interface: String?

        /// Full negotiated ciphersuite, as openconnect reports it. `cipher` above is just the bulk
        /// cipher, which is what fits on one line; this is the whole thing for the details block.
        public var ciphersuite: String?

        /// Routes openconnect added through the tunnel.
        public var securedRouteCount = 0
        /// Routes openconnect was told to keep off the tunnel.
        public var excludedRouteCount = 0
        /// True once the default route points into the tunnel, meaning all traffic is carried.
        public var carriesDefaultRoute = false

        /// How traffic is split, in the vocabulary AnyConnect uses for the same thing.
        public var tunnelMode: String? {
            if carriesDefaultRoute {
                return excludedRouteCount > 0 ? "Split Exclude" : "Full tunnel"
            }
            guard securedRouteCount > 0 else { return nil }
            return "Split Include"
        }

        /// Route counts as one line, for example "12 secured, 1 excluded".
        public var routeSummary: String? {
            guard securedRouteCount > 0 || excludedRouteCount > 0 else { return nil }
            var parts = ["\(securedRouteCount) secured"]
            if excludedRouteCount > 0 { parts.append("\(excludedRouteCount) excluded") }
            return parts.joined(separator: ", ")
        }

        public init(
            assignedIP: String? = nil,
            usingDTLS: Bool = false,
            sessionExpiry: Date? = nil,
            gatewayEndpoint: String? = nil,
            transport: String? = nil,
            cipher: String? = nil,
            connectedAt: Date? = nil,
            stats: TunnelStats? = nil,
            interface: String? = nil
        ) {
            self.assignedIP = assignedIP
            self.usingDTLS = usingDTLS
            self.sessionExpiry = sessionExpiry
            self.gatewayEndpoint = gatewayEndpoint
            self.transport = transport
            self.cipher = cipher
            self.connectedAt = connectedAt
            self.stats = stats
            self.interface = interface
        }
    }

    public enum RunnerError: Error, CustomStringConvertible {
        case binaryMissing(String)
        case alreadyRunning
        case launchFailed(String)

        public var description: String {
            switch self {
            case .binaryMissing(let path):
                return """
                    openconnect is not installed at \(path). \
                    Install it with: brew install openconnect. \
                    Settings has that command ready to copy, and a Locate button for an \
                    openconnect that is already on this Mac somewhere else.
                    """
            case .alreadyRunning:
                return "A VPN connection is already running."
            case .launchFailed(let detail):
                return "Could not start openconnect: \(detail)"
            }
        }
    }

    /// The reason a tunnel reports when the network changed under it. The controller answers it
    /// with a fresh session at once, rather than waiting out openconnect's doomed retries.
    public static let networkChangedReason = "The network changed."

    /// How the system words a connection made from an address this Mac no longer has.
    private static let addressLostWords = "Can't assign requested address"

    // MARK: - Output parsing

    /// Recognises the lines that matter in openconnect's output. Pure, so the whole state
    /// machine is testable without ever launching a process.
    public enum OutputEvent: Equatable {
        case assignedAddress(String)
        case dtlsEstablished
        case sessionExpiry(Date)
        case certificateRejected
        case authenticationFailed
        case connected
        case disconnected
        /// The gateway endpoint reached, as host:port.
        case gatewayEndpoint(String)
        /// The tunnel's TLS connection is gone: dead peer detection fired, or a read or write on it
        /// failed. It is up on paper but carrying nothing, and openconnect starts retrying.
        case peerDead
        /// Only the UDP channel is gone. The tunnel carries on over TLS while openconnect tries to
        /// open it again, so this is slower, not down.
        case dtlsLost
        /// One of openconnect's own reconnect attempts failed. Carries its reason.
        case reconnectAttemptFailed(String)
        /// A write failed because this Mac's address under the tunnel is gone: the network
        /// changed (another Wi-Fi, a new DHCP lease). openconnect's own reconnect cannot recover
        /// from that, because the host route to the gateway left with the old address.
        case localAddressLost
        /// openconnect is opening a new TLS connection to the gateway. On a live tunnel that means
        /// the old one is gone, whether or not it said why first.
        case handshaking
        /// openconnect announced a pause before its next attempt, and will say nothing until then.
        case pausing(seconds: TimeInterval)
        /// openconnect exhausted its retry window and is giving up.
        case reconnectFailed
        /// Negotiated protocol version, bulk cipher, and the full suite string.
        case ciphersuite(transport: String, cipher: String, suite: String = "")
        /// The tunnel device openconnect configured, so stats read the right interface.
        case interface(String)
        /// A route was added through the tunnel. True when it is the default route.
        case routeAdded(isDefault: Bool)
        /// A route was deliberately kept off the tunnel.
        case routeExcluded

        /// openconnect prints expiry as RFC 1123 with a numeric zone, for example
        /// `Fri, 14 Aug 2026 10:30:25 +0330`.
        private static let expiryFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "EEE, d MMM yyyy HH:mm:ss Z"
            return formatter
        }()

        public static func parse(line: String) -> OutputEvent? {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // "Configured as 10.250.232.188, with SSL connected and DTLS connected"
            if trimmed.hasPrefix("Configured as ") {
                let remainder = trimmed.dropFirst("Configured as ".count)
                let address = remainder
                    .prefix { $0 != "," && !$0.isWhitespace }
                    .trimmingCharacters(in: .whitespaces)
                return address.isEmpty ? nil : .assignedAddress(address)
            }

            if trimmed.hasPrefix("Established DTLS connection") {
                return .dtlsEstablished
            }

            // "Connected to 93.113.226.130:28015"
            if trimmed.hasPrefix("Connected to "), trimmed.contains(":") {
                let endpoint = trimmed
                    .dropFirst("Connected to ".count)
                    .trimmingCharacters(in: .whitespaces)
                // Distinguish the endpoint line from "Connected to HTTPS on <host> with ...".
                if !endpoint.contains(" ") {
                    return .gatewayEndpoint(endpoint)
                }
            }

            // "... Ciphersuite (DTLS1.2)-(DHE-CUSTOM)-(AES-256-CBC)-(SHA1)."
            if let range = trimmed.range(of: "Ciphersuite ") {
                let suite = String(trimmed[range.upperBound...])
                let parts = suite
                    .split(whereSeparator: { $0 == "(" || $0 == ")" })
                    .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-. ")) }
                    .filter { !$0.isEmpty }

                let transport = parts.first ?? ""
                // The bulk cipher is the part naming a block or stream cipher.
                let cipher = parts.first {
                    $0.contains("AES") || $0.contains("CHACHA") || $0.contains("CAMELLIA")
                } ?? ""

                if !transport.isEmpty {
                    // Everything after the protocol version, joined the way AnyConnect prints it,
                    // so the details block can show the whole negotiated suite.
                    let suite = parts.dropFirst().joined(separator: "_")
                    return .ciphersuite(transport: transport, cipher: cipher, suite: suite)
                }
            }

            // "add net 10.250.232.0: gateway 10.250.232.188" and "add net default: gateway ...".
            // A failed re-add ("...: File exists") is not a new route, so it must not be counted.
            if trimmed.hasPrefix("add net "), !trimmed.hasSuffix("File exists"),
               !trimmed.contains("Network is unreachable")
            {
                return .routeAdded(isDefault: trimmed.hasPrefix("add net default"))
            }

            // "ignoring non-forwardable exclude route 0.0.0.0/32"
            if trimmed.contains("exclude route") {
                return .routeExcluded
            }

            // "Configured tun device 'utun6'" or openconnect's "Using tun device utun6"
            if let range = trimmed.range(of: "tun device") {
                let name = String(trimmed[range.upperBound...])
                    .trimmingCharacters(in: CharacterSet(charactersIn: " '\""))
                if name.hasPrefix("utun") {
                    return .interface(name)
                }
            }

            // "Session authentication will expire at Fri, 14 Aug 2026 10:30:25 +0330"
            if let range = trimmed.range(of: "Session authentication will expire at ") {
                let raw = String(trimmed[range.upperBound...])
                    .trimmingCharacters(in: .whitespaces)
                if let date = expiryFormatter.date(from: raw) {
                    return .sessionExpiry(date)
                }
                return nil
            }

            // "DTLS Dead Peer Detection detected dead peer!". openconnect falls back to TLS and
            // keeps the tunnel (dtls.c), so on its own this is not a lost tunnel. Read as one, it
            // left a working VPN under "Reconnecting..." with nothing ever coming to clear it. When
            // the network really is gone the CSTP line below follows within a second.
            if trimmed.hasPrefix("DTLS Dead Peer Detection") {
                return .dtlsLost
            }

            // "CSTP Dead Peer Detection detected dead peer!", which is what a closed laptop lid
            // produces, and "Read error on TLS session: 5", which starts the same reconnect.
            if trimmed.contains("Dead Peer Detection detected dead peer")
                || trimmed.hasPrefix("Read error on TLS session")
                || trimmed.hasPrefix("Write error on TLS session")
            {
                return .peerDead
            }

            // "Reconnect failed" / "CSTP reconnect failed; exiting". Checked before the
            // per-attempt line, since both contain "reconnect failed".
            if trimmed.hasPrefix("Reconnect failed") || trimmed.contains("reconnect failed;") {
                return .reconnectFailed
            }

            // "SSL negotiation with mfa-vpn..."
            if trimmed.hasPrefix("SSL negotiation with ") {
                return .handshaking
            }

            // "sleep 10s, remaining timeout 30s"
            if trimmed.hasPrefix("sleep "), trimmed.contains("remaining timeout"),
               let seconds = TimeInterval(trimmed.dropFirst("sleep ".count).prefix { $0.isNumber })
            {
                return .pausing(seconds: seconds)
            }

            // "Failed to reconnect to host mfa-vpn...: Can't assign requested address"
            if trimmed.hasPrefix("Failed to reconnect to host") {
                let reason = trimmed.components(separatedBy: ": ").last ?? trimmed
                return .reconnectAttemptFailed(reason)
            }

            // "...:tls_retry_write_records:Can't assign requested address:..." after a write
            // error. Checked after the reconnect lines above, which carry the same words.
            if trimmed.contains(addressLostWords) {
                return .localAddressLost
            }

            // "Server certificate verify failed: signer not found" is informational, not fatal.
            // openconnect prints it for any privately signed certificate, which describes every
            // gateway this app is for, and then checks the certificate against --servercert and
            // carries on. Treating it as a rejection made a successful connect flash "the gateway
            // certificate did not match the pinned fingerprint" on its way to Connected, which is
            // the exact opposite of what happened. A real mismatch says so in its own words, and
            // anything else that kills the process is reported by explainEarlyExit.
            if trimmed.contains("certificate does not match")
                || trimmed.contains("certificate didn't match")
                || trimmed.contains("Server certificate mismatch")
            {
                return .certificateRejected
            }

            if trimmed.contains("Login failed")
                || trimmed.contains("Cookie was rejected")
                || trimmed.contains("Failed to complete authentication")
            {
                return .authenticationFailed
            }

            if trimmed.hasPrefix("CSTP connected") {
                return .connected
            }

            if trimmed.contains("Sent Disconnect") || trimmed.hasPrefix("Disconnected") {
                return .disconnected
            }

            return nil
        }
    }

    // MARK: - Arguments

    /// Path of the pid file this app's openconnect writes.
    ///
    /// It doubles as a signature: the path appears in the process command line, so shutdown can
    /// target *only* the process this app started. That matters because a user may well have
    /// their own openconnect running in a terminal, and killing by the name "openconnect" would
    /// take that down too. Never widen this to a bare process-name match.
    public static let pidFilePath = "/tmp/autoconnect-openconnect.pid"

    /// The exact argument list used to bring up a tunnel. Built separately from the launch so it
    /// can be asserted on in tests, and so it is reviewable without running anything.
    ///
    /// Deliberately impersonates AnyConnect: some gateways reject unknown clients.
    public static func arguments(
        profile: VPNProfile,
        serverCertHash: String,
        clientVersion: String = ConfigAuth.defaultClientVersion
    ) -> [String] {
        var arguments = [
            profile.openconnectPath,
            "--useragent", "AnyConnect Linux_64 \(clientVersion)",
            "--version-string", clientVersion,
            "--cookie-on-stdin",
            "--servercert", serverCertHash,
            "--pid-file", pidFilePath,
            // openconnect's own retry window. Its default of 300s is too long: after sleep the
            // physical interface has gone, so every attempt fails with "Can't assign requested
            // address" and the user waits five minutes watching it fail. Capping it at 30s lets a
            // brief blip be recovered cheaply by openconnect (which keeps the existing session),
            // while a real outage escalates quickly to a fresh login, which is what actually works.
            "--reconnect-timeout", "30",
        ]

        if let script = profile.vpncScriptPath {
            arguments += ["--script", script]
        }

        arguments.append("https://\(profile.host)/")
        return arguments
    }

    /// Stops a tunnel this app started in an earlier launch.
    ///
    /// Adoption leaves no child process to signal, so the pid-file marker is the only handle on it.
    /// Same command as a normal disconnect, and the same guarantee: it cannot match an openconnect
    /// the user started themselves.
    @discardableResult
    public static func shutdownAdopted() -> Bool {
        BoundedProcess.run("/usr/bin/sudo", ["-n"] + shutdownArguments())?.status == 0
    }

    /// Shutdown command. Matches on the pid-file path, which only this app's process carries.
    public static func shutdownArguments() -> [String] {
        ["/usr/bin/pkill", "-INT", "-f", pidFilePath]
    }

    /// Whether the binary the profile points at actually exists and can be run.
    public static func verifyBinary(at path: String) throws {
        guard FileManager.default.isExecutableFile(atPath: path) else {
            throw RunnerError.binaryMissing(path)
        }
    }

    // MARK: - Lifecycle

    /// Called on the main actor whenever the state changes.
    /// Every line openconnect prints, for the diagnostic log. Without it a connect that stalls
    /// after the engine starts leaves nothing behind to say where.
    public var onOutputLine: (@Sendable (String) -> Void)?
    public var onStateChange: (@Sendable (State) -> Void)?

    private var tunnel = Tunnel()
    private var pendingOutput = Data()

    /// Last few output lines, kept so a process that exits without ever connecting can say why.
    private var recentOutput: [String] = []
    private static let recentOutputLimit = 6

    /// From when openconnect has owed a line: the last one it printed, or the end of the pause that
    /// line announced.
    private var silentSince = SuspendingClock.now

    /// How long openconnect has said nothing while it should have been working.
    ///
    /// Silence is the only sign of its worst failure. During the TLS handshake it waits for the
    /// gateway with no time limit at all (`select` with a null timeout, openssl.c), and
    /// `--reconnect-timeout` counts only the pauses between attempts, never an attempt itself. An
    /// answer that never comes therefore freezes it for good, with nothing printed. Three of eight
    /// reconnects in one user's log ended that way. Counted on the suspending clock, so a Mac that
    /// was asleep is not taken for one that was waiting.
    public func silence(at now: SuspendingClock.Instant = SuspendingClock.now) -> TimeInterval {
        max(0, silentSince.duration(to: now) / .seconds(1))
    }

    /// True from the start of a handshake with the gateway until it leads somewhere. The one place
    /// openconnect freezes, and a step that otherwise answers in a fraction of a second.
    public private(set) var isInHandshake = false

    public private(set) var state: State = .disconnected {
        didSet {
            guard state != oldValue else { return }
            onStateChange?(state)
        }
    }

    public init() {}

    public private(set) var isRunning = false

    public func starting() {
        isRunning = true
        tunnel = Tunnel()
        silentSince = SuspendingClock.now
        state = .connecting
    }

    /// Pipe and XPC message boundaries can arrive between bytes of the same line.
    public func receive(_ data: Data) {
        pendingOutput.append(data)
        while let newline = pendingOutput.firstIndex(of: 10) {
            receiveLine(pendingOutput.prefix(upTo: newline))
            pendingOutput.removeSubrange(...newline)
        }
        // Keep a malformed or excessively long line from growing the buffer without limit.
        if pendingOutput.count > 128 * 1024 { pendingOutput.removeAll() }
    }

    private func receiveLine(_ data: Data) {
        let line = String(decoding: data, as: UTF8.self)
        // Never earlier than a pause already announced: a stray line during one does not end it.
        silentSince = max(silentSince, SuspendingClock.now)
        onOutputLine?(line)
        remember(line: line)
        handle(line: line)
    }

    public func launchFailed(_ message: String) {
        isRunning = false
        state = .failed(message)
    }

    // MARK: - Internals

    private func handle(line: String) {
        guard let event = OutputEvent.parse(line: line) else { return }

        switch event {
        case .handshaking: isInHandshake = true
        case .connected, .pausing, .peerDead, .reconnectAttemptFailed, .reconnectFailed,
             .disconnected: isInHandshake = false
        default: break
        }

        switch event {
        case .assignedAddress(let address):
            tunnel.assignedIP = address
            if tunnel.connectedAt == nil { tunnel.connectedAt = Date() }
            state = .connected(tunnel)

        case .dtlsEstablished:
            tunnel.usingDTLS = true
            if case .connected = state { state = .connected(tunnel) }

        case .sessionExpiry(let date):
            tunnel.sessionExpiry = date
            if case .connected = state { state = .connected(tunnel) }

        case .gatewayEndpoint(let endpoint):
            tunnel.gatewayEndpoint = endpoint
            if case .connected = state { state = .connected(tunnel) }

        case .ciphersuite(let transport, let cipher, let suite):
            tunnel.transport = transport
            if !cipher.isEmpty { tunnel.cipher = cipher }
            if !suite.isEmpty { tunnel.ciphersuite = suite }
            if case .connected = state { state = .connected(tunnel) }

        case .routeAdded(let isDefault):
            tunnel.securedRouteCount += 1
            if isDefault { tunnel.carriesDefaultRoute = true }
            if case .connected = state { state = .connected(tunnel) }

        case .routeExcluded:
            tunnel.excludedRouteCount += 1
            if case .connected = state { state = .connected(tunnel) }

        case .interface(let name):
            tunnel.interface = name
            if case .connected = state { state = .connected(tunnel) }

        case .connected:
            // "CSTP connected" is the gateway answering, not traffic going through. On a first
            // connect the device and the routes come only after the UDP handshake, which takes
            // fourteen seconds to give up where UDP is blocked: said here, "Connected" lifted the
            // internet block that long before anything used the tunnel. `assignedAddress` says it
            // then. On a reconnect the device and routes are still there, so this is the moment.
            guard tunnel.assignedIP != nil else { return }
            state = .connected(tunnel)

        case .dtlsLost:
            tunnel.usingDTLS = false
            if case .connected = state { state = .connected(tunnel) }

        case .peerDead:
            // Keep the tunnel details so the UI can still show what it was, but stop calling it
            // connected: from here nothing is getting through.
            state = .reconnecting(tunnel, reason: nil)

        case .handshaking:
            // Only on a live tunnel: the first connect opens with the same line. A tunnel that
            // ended in a read error never reports a dead peer, so this was the one sign of it, and
            // without it a reconnect that then froze sat under "Connected" with nothing watching.
            if case .connected = state { state = .reconnecting(tunnel, reason: nil) }

        case .pausing(let seconds):
            silentSince = SuspendingClock.now.advanced(by: .seconds(seconds))

        case .reconnectAttemptFailed(let reason):
            // The address under the tunnel is gone, so every later try fails the same way: in a
            // user's log not one of them ever recovered. Said as what it is, so the controller
            // starts a fresh session rather than watching the rest of them fail.
            let isHopeless = reason == Self.addressLostWords
            state = .reconnecting(tunnel, reason: isHopeless ? Self.networkChangedReason : reason)

        case .localAddressLost:
            // Also straight after `peerDead`: a failed write on the TLS session is reported first
            // and explained on the next line.
            switch state {
            case .connected, .reconnecting(_, reason: nil):
                state = .reconnecting(tunnel, reason: Self.networkChangedReason)
            default:
                break
            }

        case .reconnectFailed:
            state = .failed(
                "The tunnel dropped and could not be re-established. This usually follows sleep "
                    + "or a network change; connecting again starts a fresh session."
            )

        case .certificateRejected:
            state = .failed("The gateway certificate did not match the pinned fingerprint.")

        case .authenticationFailed:
            state = .failed("The gateway rejected the session token. Try logging in again.")

        case .disconnected:
            state = .disconnected
        }
    }

    public func exited(status: Int32) {
        isRunning = false
        if !pendingOutput.isEmpty {
            receiveLine(pendingOutput)
            pendingOutput.removeAll()
        }

        // A clean exit after being connected is a normal disconnect. Anything else is a failure,
        // and it must say something so an unexpected early exit is visible in the panel.
        switch state {
        case .failed:
            break
        case .connected, .reconnecting:
            state = .disconnected
        default:
            state = status == 0 ? .disconnected : .failed(explainEarlyExit(status: status))
        }
    }

    private func remember(line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }

        recentOutput.append(trimmed)
        if recentOutput.count > Self.recentOutputLimit {
            recentOutput.removeFirst(recentOutput.count - Self.recentOutputLimit)
        }
    }

    /// Turns an exit before the tunnel ever came up into something actionable.
    public func explainEarlyExit(status: Int32) -> String {
        let output = recentOutput.joined(separator: " ")

        if output.isEmpty {
            return "openconnect exited immediately (status \(status)) without saying why."
        }

        return "openconnect exited (status \(status)): \(output)"
    }
}
