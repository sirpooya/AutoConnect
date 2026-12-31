import AppKit
import Foundation
import AutoConnectCore
import Network

/// Drives the whole connect sequence and owns the VPN's observable state.
///
/// The four steps, in order:
/// 1. `GatewayClient.requestAuthentication()` asks the gateway how to log in.
/// 2. `SAMLLoginController` logs in in our own webview and returns the SAML token.
/// 3. `GatewayClient.completeAuthentication()` trades that token for a session token.
/// 4. `OpenConnectRunner.connect()` hands the session token to openconnect over stdin.
@MainActor
final class VPNController: ObservableObject {

    enum Phase: Equatable {
        case idle
        case contactingGateway
        case awaitingLogin
        case exchangingToken
        case startingTunnel
        case connected(OpenConnectRunner.Tunnel)
        /// The tunnel is not carrying traffic and is being re-established.
        case reconnecting(OpenConnectRunner.Tunnel, reason: String?)
        /// The tunnel is gone and an automatic attempt is queued. Distinct from `failed`, which
        /// is now only the end of the ladder: `retrying` is a working state and says so.
        case retrying(RetryStatus)
        case failed(String)

        var isConnectedPhase: Bool {
            if case .connected = self { return true }
            return false
        }

        var isWorking: Bool {
            switch self {
            case .contactingGateway, .awaitingLogin, .exchangingToken, .startingTunnel,
                 .reconnecting, .retrying:
                return true
            default:
                return false
            }
        }

        var label: String {
            switch self {
            case .idle: return "Not connected"
            case .contactingGateway: return "Contacting gateway..."
            case .awaitingLogin: return "Waiting for sign-in..."
            case .exchangingToken: return "Authenticating..."
            case .startingTunnel: return "Starting tunnel..."
            case .connected: return "Connected"
            case .reconnecting: return "Reconnecting..."
            case .retrying(let status): return status.statusText
            case .failed: return "Failed"
            }
        }

        /// What the diagnostic log records.
        ///
        /// `label` is written for the panel, where the cause gets a row of its own underneath.
        /// A log has no second row, so a phase carrying a reason has to say it here or lose it,
        /// and losing it is exactly what happened: the first log anyone sent back was twenty
        /// lines of "Contacting gateway... / Retrying soon" and not one word about why, which
        /// is no more than the user could already see on screen.
        var logLine: String {
            switch self {
            case .failed(let message):
                return "Failed: \(message)"
            case .retrying(let status):
                return "\(status.statusText) (\(status.detailText ?? "no reason given"))"
            case .reconnecting(_, let reason):
                return "Reconnecting: \(reason ?? "no reason given")"
            default:
                return label
            }
        }
    }

    @Published private(set) var phase: Phase = .idle {
        didSet {
            // Compared by the line, not the phase. The stats sampler re-sets `.connected` with
            // fresh counters every few seconds, which is a different phase but the same line,
            // and logging each one grew the file to 3.7MB of "phase: Connected".
            if phase.logLine != oldValue.logLine { DiagnosticLog.write("phase: \(phase.logLine)") }
            // The same test the switch draws itself from, so what is remembered is what it showed.
            if !isPreview, !isQuitting {
                SwitchMemory.record(isOn: phase.isConnectedPhase || phase.isWorking)
            }
            // A renewal ends the moment it has an answer, either way. `didSet` rather than a
            // line in each of the places that reach these phases, because missing one leaves
            // the flag stuck on and the next real drop silently unreported.
            switch phase {
            case .connected, .failed: isRenewing = false
            default: break
            }
            // A new attempt re-resolves what the block lets through: the network has just come
            // back, and the addresses learned before it went may have moved.
            if phase.isConnectedPhase != oldValue.isConnectedPhase { waitForRoutes() }
            let attemptStarted = phase == .contactingGateway && oldValue != .contactingGateway
            updateKillSwitch(refresh: attemptStarted)
            if phase.label != oldValue.label { timeStep() }
            // Here rather than beside each assignment, so nothing can say "reconnecting" unwatched.
            if case .reconnecting = phase {
                if case .reconnecting = oldValue {} else {
                    reconnectBegan = SuspendingClock.now
                    recoveredAt = nil
                }
                watchReconnect()
            }
            // Learn the reconnect's addresses while the network works, so a block can go up
            // instantly when it does not.
            if case .connected = phase, !(oldValue.isConnectedPhase), killSwitchEnabled {
                killSwitch.prepare(hosts: killSwitchHosts)
            }
        }
    }

    /// True while an automatic renewal is tearing the tunnel down in order to build it again.
    /// That drop is a step of the renewal rather than a disconnection, so it is reported as one:
    /// the steps in between stay quiet, and the renewal itself says that is what it is.
    @Published private(set) var isRenewing = false
    /// The connection the menu bar acts on. Assigning it switches which gateway Connect dials.
    @Published var profile: VPNProfile
    /// Every configured connection, so the panel and Settings can list and switch between them.
    @Published var profiles: [VPNProfile] = []

    /// Ticks while connected so the expiry countdown stays live.
    @Published private(set) var now = Date()

    /// Recent throughput samples, oldest first, for the sparkline. Bounded so it cannot grow
    /// without limit over a twelve-hour session.
    @Published private(set) var history: [ThroughputSample] = []

    /// One moment of throughput, in bytes per second.
    struct ThroughputSample: Equatable, Identifiable {
        let id = UUID()
        var down: Double
        var up: Double
    }

    static let historyLength = 40

    private var runner: OpenConnectRunner?
    private var sudoTunnel: SudoTunnel?
    private var connectTask: Task<Void, Never>?
    private var login: SAMLLoginController?
    private var clockTask: Task<Void, Never>?
    private var statsTask: Task<Void, Never>?
    private let statsReader = TunnelStatsReader()

    /// True for controllers built by `preview`. Suppresses anything that would touch the real
    /// machine, so a mock cannot display or disturb a live tunnel.
    private var isPreview = false

    /// Set once the app is on its way out. See `prepareToQuit`.
    private var isQuitting = false

    /// Preview only. Receives what Connect and Disconnect were asked to do, so the playground can
    /// move its own phase and the controls can be exercised without a gateway. `true` is connect.
    var onPreviewConnectRequest: ((Bool) -> Void)?

    /// Told when a connect re-pinned the gateway to a renewed certificate, so the user hears that
    /// the pin they set up changed without them. Installed by `StatusItemController`.
    var onCertificateRenewed: ((PinnedCertificate) -> Void)?

    // MARK: Reconnection

    /// Whether automatic reconnection is wanted. Off by default: an app that dials a corporate
    /// VPN unasked is worse than one that waits to be told.
    @Published var autoReconnect = UserDefaults.standard.bool(forKey: "autoconnect.autoReconnect") {
        didSet {
            UserDefaults.standard.set(autoReconnect, forKey: "autoconnect.autoReconnect")
            autoReconnect ? scheduleRenewal() : cancelRenewal()
            // Turning it off takes the queued retry with it, so a row still saying "Retrying..." had
            // nothing behind it, and turning it back on put the block up over that for good.
            if case .retrying(let status) = phase, !isPreview {
                if autoReconnect { triggerReconnect() } else {
                    phase = .failed(status.reason ?? Self.droppedReason)
                }
            }
            updateKillSwitch()
        }
    }

    // MARK: Kill switch

    /// Whether to block the internet while a dropped tunnel is being rebuilt. Off by default: it
    /// takes the whole machine offline, and nobody should find that out by surprise.
    @Published var killSwitchEnabled = UserDefaults.standard.bool(forKey: "autoconnect.killSwitch") {
        didSet {
            UserDefaults.standard.set(killSwitchEnabled, forKey: "autoconnect.killSwitch")
            updateKillSwitch()
        }
    }

    /// True while the block is actually in place, not merely wanted.
    @Published private(set) var isBlockingInternet = false

    private let killSwitch = KillSwitchController()
    /// What was last asked of `killSwitch`, so a phase change that keeps the answer the same does
    /// not update the rules again, and a late engage cannot report over a release that followed it.
    private var killSwitchWanted = false

    private static let signInHostsKey = "autoconnect.killSwitch.signInHosts"

    private let policy = ReconnectPolicy()
    private var renewalTask: Task<Void, Never>?
    private var pathMonitors: [NWPathMonitor] = []
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    /// When the Mac last went to sleep, so the wake line in the log can say for how long.
    private var sleptAt: Date?
    /// Set when a stale gateway route was found but could not be removed automatically.
    private var staleRouteHint = false
    /// Set when this launch adopted a tunnel it did not start, so Disconnect still works.
    private var adoptedPID: Int32?
    private var consecutiveFailures = 0

    /// True once the user has connected at least once this launch, or asked to connect and the
    /// gateway could not be reached, so a network change can restore a tunnel they asked for
    /// without ever starting one they did not.
    private var userHasConnected = false

    /// What the path monitor last saw. Optimistic until it reports, because the first update takes
    /// a moment to arrive and a connect must not be held up waiting to be told the network works.
    private var isNetworkAvailable = true

    /// True while an attempt is already queued.
    ///
    /// A queued retry *is* the retry. Without this, every trigger cancelled the attempt the last
    /// one had queued and moved the ladder up a rung, so a burst of them spent the whole budget
    /// without a single attempt ever running: the give-up message named three failures that had
    /// never been attempted.
    private var isRetryScheduled = false

    /// Which connect sequence is the current one, and which runner is the current one.
    ///
    /// Both exist because a renewal abandons work that has not finished talking. A cancelled
    /// connect still unwinds through its catch blocks, and an abandoned openconnect keeps printing
    /// until it dies, its output handler still holding a callback into here. Stamping each with the
    /// generation it belongs to is what stops the tail of one attempt from reporting itself over
    /// the phase of the attempt that replaced it, which is how a renewal that was still
    /// authenticating announced itself as connected.
    private var connectGeneration = 0
    private var runnerGeneration = 0

    /// Why the app is rebuilding the session, in the words the banner and the panel both use.
    private static let expiringReason = "The session is about to expire."
    private static let expiredReason = "The session expired."
    private static let droppedReason = "The tunnel dropped."

    /// How often a connected tunnel is re-examined: the countdown is redrawn, and the two ways
    /// "connected" goes stale without anything reporting it are checked for.
    private static let heartbeat: TimeInterval = 15

    /// Loads the saved connections and selects one, or starts empty. Nothing about any
    /// particular gateway is compiled in: Settings takes an address and asks it for the rest.
    /// `isPreview` is passed in rather than set afterwards: `adoptRunningTunnel` runs from here,
    /// and a flag set after `init` returned was still false while it ran, so the playground's
    /// controller adopted whatever tunnel the machine really had.
    init(profile: VPNProfile? = nil, isPreview: Bool = false) {
        self.isPreview = isPreview

        let store = VPNSettingsStore()

        if let profile {
            // An explicit profile means a preview or a test: do not touch what is on disk.
            self.profile = profile
            self.profiles = [profile]
        } else {
            // Credentials were briefly a list of their own; anything saved that way is folded
            // back into the connection that used it before the list is read.
            store.foldCredentialsIntoConnections()
            self.profiles = store.loadProfiles()
            self.profile = store.selectedProfile() ?? .empty
        }

        adoptRunningTunnel()
    }

    /// Picks up a tunnel that outlived the app.
    ///
    /// openconnect is a separate root process, so quitting or rebuilding the app leaves it running
    /// and the machine still on the VPN. Reporting "Not connected" in that state would be a lie,
    /// and Disconnect would have nothing to act on.
    private func adoptRunningTunnel() {
        guard !isPreview else { return }

        // A playground launch is a second copy of the app running beside the real one, and the
        // real one's tunnel is the user's actual network connection. Adopting it would hand a
        // dev window ownership of a live tunnel it did not start, and quitting that window would
        // take it down. The playground's own controllers are previews and were always safe; this
        // is the controller the app builds for itself before the flag is ever read.
        #if DEBUG
        guard !CommandLine.arguments.contains("--playground") else { return }
        #endif

        let decision = TunnelAdoption.decide(marker: OpenConnectRunner.pidFilePath)
        switch decision {
        case .none:
            return

        case .stalePIDFile:
            // The process is gone; clear the marker so it cannot be adopted later.
            TunnelAdoption.cleanUp(pidFilePath: OpenConnectRunner.pidFilePath)
            TunnelAdoption.forget()

        case .adopt(let pid, let snapshot):
            DiagnosticLog.write("adopt: found running tunnel, pid \(pid)")

            var tunnel = OpenConnectRunner.Tunnel(
                assignedIP: snapshot?.assignedIP,
                usingDTLS: snapshot?.usingDTLS ?? false,
                sessionExpiry: snapshot?.sessionExpiry,
                gatewayEndpoint: snapshot?.gatewayEndpoint,
                transport: snapshot?.transport,
                cipher: snapshot?.cipher,
                connectedAt: snapshot?.connectedAt,
                interface: snapshot?.interface
            )
            // A tunnel adopted without a snapshot still has to report statistics, so find its
            // device and address from the system rather than showing an empty details block.
            if tunnel.interface == nil || tunnel.assignedIP == nil,
               let discovered = TunnelAdoption.discoverTunnel()
            {
                tunnel.interface = tunnel.interface ?? discovered.interface
                tunnel.assignedIP = tunnel.assignedIP ?? discovered.address
                DiagnosticLog.write(
                    "adopt: discovered \(discovered.interface) \(discovered.address)"
                )
            }

            tunnel.ciphersuite = snapshot?.ciphersuite
            tunnel.securedRouteCount = snapshot?.securedRouteCount ?? 0
            tunnel.excludedRouteCount = snapshot?.excludedRouteCount ?? 0
            tunnel.carriesDefaultRoute = snapshot?.carriesDefaultRoute ?? false

            // Point at the connection this tunnel belongs to, so Disconnect and the row's title
            // describe what is actually running.
            if let profileID = snapshot?.profileID,
               let owner = profiles.first(where: { $0.id == profileID })
            {
                profile = owner
            }

            adoptedPID = pid
            userHasConnected = true
            phase = .connected(tunnel)
            startClock()

            // Everything a connect would have started, because an adopted tunnel has none of it:
            // no runner watching its output, no renewal scheduled, no wake handling. Without this
            // it sat on "Connected" for as long as the app stayed open, however long ago its
            // session ended, which is exactly what a countdown reading "expired" beside a green
            // dot was showing.
            startNetworkMonitorIfNeeded()
            startSleepWakeObservers()
            if autoReconnect { scheduleRenewal() }
        }
    }

    /// Saves what cannot be read back from the system later: expiry, endpoint, cipher, routes.
    private func rememberLiveTunnel(_ tunnel: OpenConnectRunner.Tunnel) {
        guard !isPreview else { return }

        TunnelAdoption.record(
            TunnelAdoption.Snapshot(
                profileID: profile.id,
                assignedIP: tunnel.assignedIP,
                interface: tunnel.interface,
                gatewayEndpoint: tunnel.gatewayEndpoint,
                transport: tunnel.transport,
                cipher: tunnel.cipher,
                ciphersuite: tunnel.ciphersuite,
                sessionExpiry: tunnel.sessionExpiry,
                connectedAt: tunnel.connectedAt,
                usingDTLS: tunnel.usingDTLS,
                securedRouteCount: tunnel.securedRouteCount,
                excludedRouteCount: tunnel.excludedRouteCount,
                carriesDefaultRoute: tunnel.carriesDefaultRoute
            )
        )
    }

    // MARK: - Connections

    /// Makes one connection the active one, both here and on disk.
    func select(profileID: UUID) {
        guard let chosen = profiles.first(where: { $0.id == profileID }) else { return }

        let store = VPNSettingsStore()
        store.selectedProfileID = profileID
        store.save(profile: chosen)
        profile = chosen
    }

    /// Re-reads the connection list, after Settings has added, edited or removed one.
    func reloadProfiles() {
        let store = VPNSettingsStore()
        profiles = store.loadProfiles()

        // Keep pointing at the same connection when it still exists, so an edit elsewhere does
        // not silently move the menu bar onto a different gateway.
        if let current = profiles.first(where: { $0.id == profile.id }) {
            profile = current
        } else {
            profile = store.selectedProfile() ?? .empty
        }
    }

    /// Builds a controller parked in a fixed phase, for the playground and for previews.
    ///
    /// Nothing is started: no gateway call, no process, no clock, and crucially no stats polling.
    /// A preview that polled would read whatever `utun` device happens to exist on the machine,
    /// so a mock would silently display the user's real tunnel, and each sample would overwrite
    /// `referenceDate` with the wall clock, turning a "2h" uptime into months.
    static func preview(
        phase: Phase,
        profile: VPNProfile = .example,
        referenceDate: Date = Date()
    ) -> VPNController {
        // Pass the profile explicitly so a preview never picks up saved settings.
        let controller = VPNController(profile: profile, isPreview: true)
        controller.phase = phase
        controller.now = referenceDate
        return controller
    }

    // MARK: - Derived display values

    var tunnel: OpenConnectRunner.Tunnel? {
        switch phase {
        case .connected(let tunnel): return tunnel
        case .reconnecting(let tunnel, _): return tunnel
        default: return nil
        }
    }

    /// Why the tunnel is being re-established, when openconnect said.
    var reconnectReason: String? {
        if case .reconnecting(_, let reason) = phase { return reason }
        return nil
    }

    /// Time left before the gateway forces a re-authentication, as "11h 52m".
    var timeRemaining: String? {
        guard let expiry = tunnel?.sessionExpiry else { return nil }
        let seconds = Int(expiry.timeIntervalSince(now))
        guard seconds > 0 else { return "expired" }

        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        return hours > 0 ? "\(hours)h \(minutes)m" : "\(minutes)m"
    }

    /// True when this app has an openconnect running, including one adopted from a previous
    /// launch or one still coming up. Quitting has to tear those down too, not just a tunnel that
    /// finished connecting.
    var hasRunningTunnel: Bool {
        runner?.isRunning == true || sudoTunnel?.isRunning == true || adoptedPID != nil
    }

    var isConnected: Bool {
        if case .connected = phase { return true }
        return false
    }

    /// How long the tunnel has been up, as "2h 14m" or "6m".
    var uptime: String? {
        guard let start = tunnel?.connectedAt else { return nil }
        let seconds = max(0, Int(now.timeIntervalSince(start)))

        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m" }
        return "\(seconds)s"
    }

    /// Protocol and cipher as one line, for example "DTLS1.2 / AES-256-CBC".
    var transportSummary: String? {
        guard let tunnel else { return nil }
        let transport = tunnel.transport ?? (tunnel.usingDTLS ? "DTLS" : nil)
        guard let transport else { return nil }

        if let cipher = tunnel.cipher { return "\(transport) / \(cipher)" }
        return transport
    }

    // MARK: - Connect

    /// `userInitiated` is false only for `renew`, which drives this from inside the retry ladder.
    /// A person clicking Connect, or flicking the switch back on during a countdown, is saying to
    /// try now: the wait is cancelled and the ladder starts over, or a connection that failed six
    /// times this morning would give up on its second try this afternoon.
    func connect(userInitiated: Bool = true) {
        // A preview controller must never touch the machine. Without this, Connect in the
        // playground ran the real sequence against the example gateway: a webview sign-in, and
        // then openconnect. The playground gets the request instead, and moves its own state.
        guard !isPreview else {
            onPreviewConnectRequest?(true)
            return
        }
        guard connectTask == nil, !isConnected else { return }

        // The panel offers Set Up rather than Connect until this holds, so reaching here means a
        // keyboard shortcut or a stale profile. Say what is missing instead of POSTing to
        // "https:///" and failing with something about a malformed URL.
        guard profile.isComplete else {
            phase = .failed("This connection is not set up yet. Add a gateway in Settings.")
            return
        }

        // The panel asks for the one-time password while setup is missing, so reaching here
        // without it means a keyboard shortcut. Say what is needed.
        guard PrivilegedAccessModel.shared.status != .needsApproval else {
            phase = .failed(
                "AutoConnect needs a one-time approval to start the VPN. Click Allow in the menu bar panel."
            )
            return
        }

        if userInitiated {
            cancelRenewal()
            consecutiveFailures = 0
        }

        // Connecting while the internet is blocked is getting back a tunnel that dropped, however
        // it was asked for. Cancelling had cleared this, and the next connect then stopped at the
        // first thing that went wrong, with the internet still off.
        //
        // So is switching off and on again: a tunnel can be dead for a minute before openconnect
        // says so, and until then the panel shows "Connected" over nothing. An ordinary disconnect
        // does not block, so that flip had the Mac online without the VPN for the whole sign-in.
        if killSwitchWanted || isFlippingBackOn { userHasConnected = true }

        // Deliberately not `userHasConnected` here. It gates the retry ladder, and set at the
        // top of an attempt it made asking to connect indistinguishable from having connected,
        // so a first connect that failed on something settled went onto the ladder instead of
        // onto the screen. That is how a missing sudo rule presented as nothing but "Retrying":
        // `.failed` is the only phase with an error row, and the ladder never reached it.
        startNetworkMonitorIfNeeded()
        startSleepWakeObservers()

        connectGeneration += 1
        let generation = connectGeneration

        connectTask = Task { [weak self] in
            // The sign-in window takes focus, which would otherwise dismiss the transient panel
            // before the user could see the result. Only for a connect somebody clicked: letting
            // go of the pin shows the panel, so every automatic attempt ended by opening it over
            // whatever the user was doing, as often as every few seconds while a gateway was away.
            if userInitiated {
                await PanelPin.pinned {
                    await self?.runConnectSequence(generation: generation, isAutomatic: false)
                }
            } else {
                await self?.runConnectSequence(generation: generation, isAutomatic: true)
            }
            // Only when it is still ours. A renewal cancels this task and starts another, and
            // clearing the handle blindly left the controller believing nothing was in flight,
            // which is a second connect one click away.
            guard let self, generation == self.connectGeneration else { return }
            self.connectTask = nil
        }
    }

    // MARK: - Picking up where the last launch left off

    private static let resumingReason = "The VPN was on when AutoConnect last closed."

    /// Switches the VPN back on if it was on when the app last ended, however it ended: a crash,
    /// a restart, an update or a quit.
    ///
    /// Treated as getting back a tunnel that dropped rather than as a first connect, because that
    /// is what it is: the retries own it, and the block, for someone who has it on, covers the
    /// sign-in, when every other login item is reaching for the network too.
    func resumeIfLeftOn() {
        guard !isPreview, SwitchMemory.wasOn() else { return }
        // A playground launch runs beside the real app, and must not start a second tunnel.
        #if DEBUG
        guard !CommandLine.arguments.contains("--playground") else { return }
        #endif

        Task { [weak self] in
            // The setup check takes a moment, and dialling before it answers could start an
            // engine that an update is about to replace.
            let deadline = ContinuousClock.now + .seconds(10)
            while PrivilegedAccessModel.shared.status == .checking, .now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let self, SwitchMemory.shouldResume(
                wasOn: SwitchMemory.wasOn(),
                isIdle: self.phase == .idle && self.connectTask == nil,
                isConfigured: self.profile.isComplete,
                needsApproval: PrivilegedAccessModel.shared.needsApproval
            ) else { return }

            DiagnosticLog.write("launch: the VPN was left on, switching it back on")
            self.userHasConnected = true
            self.showRetrying(reason: Self.resumingReason, waitingForNetwork: true)
            // At login the app is up before the Wi-Fi is. With automatic reconnecting on, the
            // monitor's first report of a working adapter starts the attempt.
            self.startNetworkMonitorIfNeeded()
            if !self.autoReconnect { self.connectOnceNetworkIsUp() }
        }
    }

    /// The one attempt a launch makes with automatic reconnecting off, where nothing else would
    /// start it and an attempt over a network that is not up yet would be the only one.
    private func connectOnceNetworkIsUp() {
        cancelRenewal()
        renewalTask = Task { [weak self] in
            while let self, !self.adaptersUp.values.contains(true) {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
            }
            guard let delay = self?.policy.networkSettleDelay else { return }
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.connect(userInitiated: false)
        }
    }

    /// Keeps the switch's position as it is now. Quitting takes the tunnel down through
    /// `disconnect`, which would otherwise be remembered as the user switching it off.
    func prepareToQuit() {
        isQuitting = true
    }

    /// When, and from which connection, the user last switched off a tunnel that was up.
    private var switchedOff: (at: ContinuousClock.Instant, profileID: UUID)?

    /// Whether this connect is the second half of switching off and on again.
    private var isFlippingBackOn: Bool {
        guard let switchedOff, switchedOff.profileID == profile.id else { return false }
        return switchedOff.at.duration(to: .now) < .seconds(10)
    }

    /// Moves the phase on behalf of one connect sequence, and drops anything a superseded sequence
    /// still has to say.
    private func report(_ next: Phase, generation: Int) {
        guard generation == connectGeneration else { return }
        phase = next
    }

    /// Reports a failed attempt, and lets the retry ladder decide whether to try another.
    ///
    /// The plain `report` stays for failures no retry can clear, such as a certificate that does
    /// not hash to the pin: dialling that again only repeats the alarm. These are the ones a retry
    /// genuinely can clear, a gateway that timed out being the ordinary case, and until now none of
    /// them scheduled anything at all. An attempt that died reaching the gateway simply stopped,
    /// which is the other half of "it should have kept trying": the ladder existed but only a
    /// tunnel that had already been built could get onto it.
    private func reportFailure(
        _ message: String, _ failure: ReconnectPolicy.Failure = .refused, generation: Int
    ) {
        guard generation == connectGeneration else { return }

        // Asking to connect while the gateway cannot be reached is asking for the tunnel once the
        // network is back, not for an error. From here the attempt is on the retry loop, and the
        // block covers the wait like any other gap. A failure the gateway caused still lands on
        // the screen, which is why this is not set at the top of every connect.
        if failure == .unreachable || !isNetworkAvailable, autoReconnect, !userHasConnected {
            DiagnosticLog.write("connect: gateway unreachable, waiting for it")
            userHasConnected = true
        }

        // The phase is set once, by whichever of these two owns the outcome. Passing through
        // `.failed` on the way to a queued retry was not free: the notifier reads every phase, so
        // a transient drop announced "VPN failed" and then, three seconds later, "reconnecting".
        if autoReconnect, userHasConnected,
           scheduleRetryAfterFailure(reason: message, failure) { return }
        phase = .failed(message)
    }

    private func runConnectSequence(generation: Int, isAutomatic: Bool) async {
        // However this ends, the login is over. Held while it runs so a disconnect can close its
        // window; left behind on a failure it would be a window nobody can close from outside.
        //
        // Guarded on the generation for the same reason as `report`: a sequence that has been
        // superseded must not clear the login window belonging to the one that replaced it, which
        // would leave that one waiting on a continuation nothing can resume.
        defer { if generation == connectGeneration { login = nil } }

        do {
            DiagnosticLog.startSession()
            // The target, because "could not reach the gateway" means nothing without knowing
            // which gateway, over which binary. No username and no password source: neither
            // helps read a failure, and a log is a file people paste into public issues.
            DiagnosticLog.write(
                "target: \(profile.host), group \(profile.tunnelGroup.isEmpty ? "(none)" : profile.tunnelGroup)"
            )

            // Step 1.
            report(.contactingGateway, generation: generation)
            await clearStaleGatewayRoute()

            let client = GatewayClient(profile: profile)
            let authRequest = try await client.requestAuthentication()

            // The answer can arrive in the same moment this attempt is replaced, too late for the
            // cancel to stop it. Going on would open a second sign-in window beside the new one.
            guard generation == connectGeneration else { return }

            // Before the sign-in window exists: it pins the gateway too, and so does openconnect,
            // and both read the profile.
            if let renewed = client.renewedCertificate { adoptRenewedCertificate(renewed) }

            // Step 2.
            report(.awaitingLogin, generation: generation)
            let login = SAMLLoginController(
                authRequest: authRequest,
                profile: profile,
                credentials: autofillCredentials(),
                isAutomatic: isAutomatic
            )
            self.login = login
            // However it ends. A host the block has never seen cannot load, so it never came to the
            // end of a sign-in either, and was never let through: remembered on the way, the next
            // attempt reaches it.
            defer { rememberSignInHosts(login.visitedHosts) }
            let ssoToken = try await login.obtainSSOToken()

            // Remember which identity provider this gateway uses, so Settings can offer that
            // site's saved password first. Nothing depends on it being right.
            if let idpHost = login.observedIdPHost, idpHost != profile.idpHost {
                profile.idpHost = idpHost
                persistProfile()
            }

            // Step 3.
            report(.exchangingToken, generation: generation)
            let complete = try await client.completeAuthentication(
                authRequest: authRequest,
                ssoToken: ssoToken
            )

            // Step 4. The gateway states its own fingerprint; cross-check it against the pin so
            // a gateway cannot talk us into trusting a certificate we did not expect.
            if let pinned = profile.normalizedCertificateSHA1,
               complete.serverCertHash.uppercased() != pinned
            {
                report(
                    .failed(
                        "The gateway reported certificate \(complete.serverCertHash), "
                            + "which does not match the pinned fingerprint. Refusing to connect."
                    ),
                    generation: generation
                )
                return
            }

            // Nothing below this line should start a process on behalf of a sequence that has
            // already been replaced: that is how two openconnects end up racing for one tunnel.
            guard generation == connectGeneration else { return }

            report(.startingTunnel, generation: generation)
            startTunnel(
                sessionToken: complete.sessionToken,
                serverCertHash: complete.serverCertHash
            )
        } catch let error as SAMLLoginController.LoginError {
            DiagnosticLog.write("login error: \(error)")
            // Backing out of the login window is not a failure worth shouting about.
            if case .cancelled = error {
                report(.idle, generation: generation)
            } else if error.isTerminal {
                // Rejected credentials and a bad certificate are the login half of the rule the
                // pin check below already follows: dialling again only repeats the alarm, and here
                // it also spends the corporate account's lockout budget on a password the gateway
                // has already refused.
                report(.failed(error.errorDescription ?? "\(error)"), generation: generation)
            } else {
                reportFailure(
                    error.errorDescription ?? "\(error)", error.failure, generation: generation
                )
            }
        } catch let error as GatewayClient.ClientError {
            DiagnosticLog.write("gateway error: \(error)")
            // Terminal, like the login's own certificate refusal: dialling again only repeats it.
            if case .certificateRejected = error {
                report(.failed(error.description), generation: generation)
                return
            }
            // A stale route makes the gateway unreachable, and the symptom is a timeout. Say what
            // is actually wrong, and exactly how to fix it, rather than blaming the network.
            if staleRouteHint {
                reportFailure(
                    "The gateway could not be reached because AutoConnect could not clear a "
                        + "route left by a previous VPN session.",
                    generation: generation
                )
            } else {
                reportFailure(
                    error.description,
                    error.isUnreachable ? .unreachable : .refused,
                    generation: generation
                )
            }
        } catch {
            // The type as well as the text: an unclassified error is the one case where the
            // sentence shown to the user is the least informative thing available.
            DiagnosticLog.write("error: \(type(of: error)) \(error)")
            reportFailure(error.localizedDescription, generation: generation)
        }
    }

    /// Re-pins the connection to the certificate the gateway renewed to.
    ///
    /// Only reached for a certificate a public authority vouches for under the gateway's own name
    /// (`GatewayClient.decide`). The old pin and the new one both go in the log, so a re-pin is
    /// never something that happened without a trace.
    private func adoptRenewedCertificate(_ renewed: PinnedCertificate) {
        let expires = renewed.notAfter.map { "expires \($0.formatted(date: .abbreviated, time: .omitted))" }
            ?? "no expiry"
        DiagnosticLog.write(
            "pin: gateway certificate renewed, \(profile.normalizedCertificateSHA1 ?? "none") -> "
                + "\(renewed.sha1), issuer \(renewed.issuer ?? "unknown"), \(expires)"
        )
        profile.certificateSHA1 = renewed.sha1
        profile.certificate = renewed
        persistProfile()
        onCertificateRenewed?(renewed)
    }

    /// Writes the active connection back into the saved list, not just the single-profile key,
    /// or the change is lost the next time the list is read.
    private func persistProfile() {
        VPNSettingsStore().upsert(profile)
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        }
    }

    /// A crashed tunnel can leave a route pointing at an old local gateway.
    private func clearStaleGatewayRoute() async {
        guard let host = URLComponents(string: "https://\(profile.host)/")?.host else { return }
        staleRouteHint = await Task.detached(priority: .userInitiated) {
            guard case .stale(let route) = RoutePreflight.check(address: host) else { return false }
            return !RoutePreflight.clear(route)
        }.value
    }

    /// Gathers what autofill needs, or nil when there is nothing useful to fill.
    ///
    /// The password is read from the Keychain at connect time, and the one-time code is produced
    /// by a closure so it is generated at the instant the field is reached rather than seconds
    /// earlier, when it might already have rolled over.
    private func autofillCredentials() -> LoginFormFiller.Credentials? {
        // With no username there is nothing to start from, so let the user drive.
        let username = profile.username
        guard !username.isEmpty else { return nil }

        let password = passwordForAutofill()

        let otpAccountID = profile.otpAccountID
        let accountStore = KeychainStore()

        return LoginFormFiller.Credentials(
            username: username,
            password: password,
            oneTimeCode: {
                guard let otpAccountID,
                      let account = (try? accountStore.loadAccounts())?
                        .first(where: { $0.id == otpAccountID }),
                      let secret = try? accountStore.secret(for: otpAccountID)
                else {
                    return nil
                }

                return TOTP.generate(
                    secret: secret,
                    algorithm: account.algorithm,
                    digits: account.digits,
                    period: account.period
                )
            }
        )
    }

    /// The password to type into the IdP page, from wherever the profile says it lives.
    ///
    /// Never fails closed: any source that comes up empty just means the login window opens with
    /// the password field blank and the user finishes by hand.
    private func passwordForAutofill() -> String? {
        switch profile.passwordSource {
        case .ask:
            return nil

        case .stored:
            return VPNSettingsStore().password(account: profile.credentialAccount)

        case .loginKeychain:
            guard let server = profile.passwordKeychainServer else { return nil }
            // This is the call that makes macOS ask permission, which is why it happens here,
            // at connect time, rather than while Settings is merely listing candidates.
            return try? LoginKeychain.password(server: server, account: profile.username)
        }
    }

    private func startTunnel(sessionToken: String, serverCertHash: String) {
        let runner = OpenConnectRunner()
        self.runner = runner

        runnerGeneration += 1
        let generation = runnerGeneration
        runner.onStateChange = { [weak self] state in
            MainActor.assumeIsolated {
                self?.apply(runnerState: state, generation: generation)
            }
        }
        // openconnect reads the session cookie from stdin and never prints it, so its output is
        // safe to keep; capped so a chatty line cannot bloat the file.
        runner.onOutputLine = { line in
            DiagnosticLog.write("openconnect: \(line.prefix(300))")
        }
        runner.starting()

        // A tunnel says "connected" within seconds or not at all. Waiting on silence forever is
        // what "Starting tunnel..." once looked like, so a minute without a word is reported
        // rather than shown as progress.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard let self, self.runnerGeneration == generation,
                  case .startingTunnel = self.phase
            else { return }
            DiagnosticLog.write("tunnel: no word from openconnect after 60s")
            // Whatever the engine did, it is not trusted from here: take it down so the phase
            // never says "failed" over a tunnel that is in fact holding the routes.
            _ = self.teardownTunnelProcess()
            self.reportFailure(
                "The VPN engine did not report back. Quit and reopen AutoConnect, then try again.",
                generation: self.connectGeneration
            )
        }

        let tunnel = SudoTunnel(runner: runner)
        sudoTunnel = tunnel
        if let error = tunnel.start(
            gateway: profile.host, serverCertHash: serverCertHash, sessionToken: sessionToken
        ) {
            DiagnosticLog.write("tunnel: \(error)")
            runner.launchFailed(error)
        }
    }

    private func apply(runnerState state: OpenConnectRunner.State, generation: Int) {
        // An abandoned openconnect keeps printing until it dies, and its output handler is still
        // holding this callback. Anything but the current runner is ignored: without this, the tail
        // of a torn-down tunnel reported itself over the connect that replaced it, so a renewal
        // that was still authenticating showed, and announced, "Connected".
        guard generation == runnerGeneration else { return }

        switch state {
        case .disconnected:
            stopClock()
            TunnelAdoption.forget()
            // A tunnel that dropped on its own is exactly what auto-reconnect is for. `.idle`
            // only when nothing is going to be tried, or the panel says "Not connected" beside a
            // switch that is still on and a retry that is already counting down.
            if autoReconnect, userHasConnected,
               scheduleRetryAfterFailure(reason: Self.droppedReason) { return }
            phase = .idle

        case .connecting:
            phase = .startingTunnel

        case .connected(let tunnel):
            phase = .connected(tunnel)
            consecutiveFailures = 0
            // A tunnel that came up is the evidence the retry ladder waits for. Anything that
            // drops from here is worth dialling again, because it worked once.
            userHasConnected = true
            // Anything queued is moot, including a retry that openconnect's own recovery beat.
            cancelRenewal()
            startClock()
            rememberLiveTunnel(tunnel)
            if autoReconnect { scheduleRenewal() }

        case .reconnecting(let tunnel, let reason):
            // openconnect is retrying on its own. Show it honestly and leave it to try; our own
            // policy takes over if it gives up, and `watchReconnect` if it freezes.
            phase = .reconnecting(tunnel, reason: reason)
            setStatsPolling(false)

            // Except after a network change: the host route to the gateway went with the old
            // address, so openconnect's retries go into its own tunnel and fail for 30s while
            // the menu bar waits. A fresh session sets the routes up again on the new network.
            if reason == OpenConnectRunner.networkChangedReason {
                DiagnosticLog.write("network: changed under the tunnel, starting a fresh session")
                triggerReconnect()
            }

        case .failed(let message):
            stopClock()
            if autoReconnect, userHasConnected,
               scheduleRetryAfterFailure(reason: message) { return }
            phase = .failed(message)
        }
    }

    // MARK: - Reconnection

    /// Schedules a renewal shortly before the gateway's session expires, so a twelve-hour day does
    /// not end with an abrupt disconnection mid-task.
    private func scheduleRenewal() {
        cancelRenewal()
        guard !isPreview, autoReconnect else { return }

        switch policy.decideRenewal(expiry: tunnel?.sessionExpiry, now: Date()) {
        case .wait, .giveUp:
            return
        case .reconnectNow:
            renew(reason: Self.expiringReason)
        case .reconnect(let delay):
            renewalTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                self?.renew(reason: Self.expiringReason)
            }
        }
    }

    /// Queues another attempt after one that really was made and really did fail.
    ///
    /// Only a completed attempt belongs here. A trigger, meaning the network coming back or the
    /// machine waking, goes through `triggerReconnect` instead, because it is not evidence that the
    /// gateway is unwilling. Counting triggers is what stopped automatic retries during a
    /// half-minute network drop: a recovering network is reported several times over, and each
    /// report both spent a rung of the ladder and cancelled the retry the previous one had queued,
    /// so the budget ran out having never once let an attempt run.
    /// Returns whether the phase now describes what is going to happen, so the caller does not
    /// overwrite it with a settled `.failed` that is not true.
    @discardableResult
    private func scheduleRetryAfterFailure(
        reason: String? = nil, _ failure: ReconnectPolicy.Failure = .refused
    ) -> Bool {
        guard !isPreview else { return false }

        // A retry is already queued and `phase` is already the `.retrying` that describes it.
        // Saying so is what stops a second failure arriving behind the first from replacing it
        // with "Failed".
        guard !isRetryScheduled else { return true }

        // Asked before the count moves, so a decision to hold can leave the count alone.
        let decision = policy.decideAfterFailure(
            consecutiveFailures: consecutiveFailures + 1,
            isNetworkAvailable: isNetworkAvailable,
            failure: failure,
            lastFailure: reason
        )

        // No path to attempt over. The ladder stays whole for when the network is back, and the
        // monitor is what starts the next attempt. It is still shown, because an app quietly
        // waiting on a network looks exactly like an app that has given up.
        if case .wait = decision {
            showRetrying(reason: reason, waitingForNetwork: true)
            return true
        }

        cancelRenewal()
        // Only a refusal is held against the gateway.
        if failure == .refused { consecutiveFailures += 1 }

        switch decision {
        case .giveUp(let giveUpReason):
            phase = .failed(giveUpReason)
            consecutiveFailures = 0
            return true
        case .reconnect(let delay):
            scheduleRetry(after: delay, reason: reason)
            return true
        case .wait, .reconnectNow:
            renew(reason: Self.droppedReason)
            return true
        }
    }

    /// Puts the panel on the waiting state without changing what is queued.
    private func showRetrying(reason: String?, waitingForNetwork: Bool) {
        phase = .retrying(RetryStatus(isWaitingForNetwork: waitingForNetwork, reason: reason))
    }

    /// Starts an attempt because the situation changed, not because one failed: the network came
    /// back, or the machine woke to find the tunnel device gone.
    ///
    /// Deliberately outside the failure ladder. The attempt this queues will spend a rung itself if
    /// it fails, so charging the trigger as well punished the network for recovering. Delayed by
    /// `networkSettleDelay` so a network that returns in pieces produces one attempt, not five.
    private func triggerReconnect() {
        guard !isPreview, autoReconnect, userHasConnected, !isRetryScheduled else { return }

        cancelRenewal()
        var reason: String?
        if case .retrying(let status) = phase { reason = status.reason }
        scheduleRetry(after: policy.networkSettleDelay, reason: reason)
    }

    /// Queues exactly one attempt, and marks it queued so nothing replaces it.
    private func scheduleRetry(after delay: TimeInterval, reason: String? = nil) {
        isRetryScheduled = true
        showRetrying(reason: reason, waitingForNetwork: false)
        renewalTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.isRetryScheduled = false
            self.renew(reason: Self.droppedReason)
        }
    }

    /// Tears down and reconnects. The IdP cookie usually survives in the webview's persistent
    /// store, so this often completes without any typing.
    ///
    /// `reason` is what the panel and the banner both say. A renewal used to pass in silence, on
    /// the grounds that nothing about the connection had changed; it had, for the seconds the
    /// rebuild takes, and a gap nobody was told about reads as a fault.
    private func renew(reason: String? = nil) {
        guard autoReconnect, userHasConnected else { return }

        isRenewing = true
        cancelRenewal()

        // The phase has to leave `.connected` before the connect starts, because `connect()`
        // refuses to run while the app believes a tunnel is up. During a renewal it still did:
        // that guard is what made a renewal kill the tunnel and then not rebuild it, leaving the
        // machine with no connection until some later failure happened to schedule a retry.
        if case .connected(let live) = phase {
            phase = .reconnecting(live, reason: reason)
        }

        abandonAttempt()
        if let error = teardownTunnelProcess() {
            isRenewing = false
            phase = .failed(error)
            return
        }

        connect(userInitiated: false)
    }

    /// Ends the attempt in flight, if there is one, together with its sign-in window, and makes
    /// sure nothing it still has to say is heard.
    ///
    /// Cancelling the task is not enough while a sign-in is on screen: it is parked on a
    /// continuation the window will never resume, so the window itself has to be told to go. A
    /// retry once skipped that, which leaves the old window up beside the new one, and a password
    /// typed into it goes nowhere.
    private func abandonAttempt() {
        connectGeneration += 1
        login?.cancel()
        login = nil
        connectTask?.cancel()
        connectTask = nil
    }

    // MARK: - Trying again by hand

    /// True once one step of a connect has gone on for longer than a working one does.
    @Published private(set) var isStepSlow = false
    private var stepTimer: Task<Void, Never>?
    private static let slowStep: TimeInterval = 20

    private func timeStep() {
        stepTimer?.cancel()
        if isStepSlow { isStepSlow = false }
        guard phase.isWorking, !isPreview else { return }
        stepTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.slowStep))
            guard !Task.isCancelled else { return }
            self?.isStepSlow = true
        }
    }

    /// Whether the panel offers Try Again: the VPN should be up and is not. A first connect that is
    /// simply working through its steps does not need it, unless one of them is taking too long.
    var canTryAgain: Bool {
        switch phase {
        case .idle, .connected:
            return false
        case .reconnecting, .retrying, .failed:
            return true
        case .contactingGateway, .awaitingLogin:
            return userHasConnected || isStepSlow
        case .exchangingToken, .startingTunnel:
            // Nearly there, and the last step takes 14 seconds where UDP is blocked. Offering to
            // start over from here would cost somebody their password for nothing.
            return isStepSlow
        }
    }

    /// Gives up on whatever is running and starts over now.
    ///
    /// What someone looking at "Reconnecting..." did by hand was cancel and connect again. That
    /// goes through "Not connected", which is them saying stop. This never does: the internet stays
    /// blocked throughout, and the retries still own whatever comes next.
    func tryAgain() {
        guard !isPreview else {
            onPreviewConnectRequest?(true)
            return
        }
        guard canTryAgain else { return }

        DiagnosticLog.write("user: Try Again, from \(phase.label)")
        cancelRenewal()
        abandonAttempt()
        if let error = teardownTunnelProcess() {
            phase = .failed(error)
            return
        }
        connect()
    }

    /// Forgets the current runner, so nothing it says afterwards is acted on.
    private func discardRunner() {
        runnerGeneration += 1
        runner = nil
    }

    /// Stops whatever openconnect this app is responsible for, whether it started it or adopted it
    /// from a previous launch, and forgets it.
    ///
    /// The adopted case is the one that was missing: an adopted tunnel has no child process to
    /// signal, so a renewal that only told the runner to stop left the old openconnect running and
    /// started a second one beside it.
    @discardableResult
    private func teardownTunnelProcess() -> String? {
        // openconnect puts the ordinary route back as it exits. A renewal raises the block and
        // takes the tunnel down in the same breath, so without this the two raced, and everything
        // on the Mac could go out beside the VPN until the block was in.
        if killSwitchWanted { killSwitch.waitUntilSettled() }

        if let tunnel = sudoTunnel {
            tunnel.stop()
            sudoTunnel = nil
        } else if let pid = adoptedPID, TunnelAdoption.isRunning(pid: pid) {
            // A tunnel this app started in an earlier launch: no child process to signal, so the
            // pid-file marker is the handle.
            guard OpenConnectRunner.shutdownAdopted() else {
                return "The VPN could not be disconnected. Quit AutoConnect to stop it."
            }
        }

        discardRunner()
        adoptedPID = nil
        TunnelAdoption.forget()
        TunnelAdoption.cleanUp(pidFilePath: OpenConnectRunner.pidFilePath)
        return nil
    }

    // MARK: - Watchdog

    /// Re-examines a tunnel that claims to be connected, once per heartbeat.
    ///
    /// The renewal timer alone is not enough to trust a twelve-hour session to. The machine sleeps,
    /// a timer that long fires late or not at all, and a tunnel adopted at launch never had one
    /// scheduled. Asking the question on every tick instead means the worst case is one interval
    /// late rather than never, which is the whole difference between a session that renews itself
    /// and one that sits on "Connected" beside a countdown reading "expired".
    private func checkTunnelHealth() {
        guard !isPreview, case .connected(let live) = phase else { return }

        switch policy.evaluateHealth(
            expiry: live.sessionExpiry,
            now: Date(),
            isProcessAlive: isTunnelProcessAlive
        ) {
        case .healthy:
            break

        case .renewDue:
            // Nothing to do without permission to dial. The countdown says how long is left, and
            // the user can renew by hand.
            guard autoReconnect else { return }
            renew(reason: Self.expiringReason)

        case .expired:
            sessionExpired()

        case .processGone:
            tunnelProcessVanished()
        }
    }

    /// True while this app's own connect sequence is running, so nothing schedules a second one
    /// over it.
    ///
    /// The sequence, not the phase: openconnect's own retries also leave the phase working, and
    /// taking over from those on a network change is deliberate and older than this. What must not
    /// happen is a renewal restarting itself, which its own teardown otherwise causes: bringing a
    /// tunnel down is a network change too.
    private var isAttemptInFlight: Bool { connectTask != nil }

    /// True while openconnect is rebuilding the tunnel on its own.
    ///
    /// Its own retries are worth waiting out: they usually succeed, and they keep the session
    /// rather than sending the user back through the identity provider. This is the state that read
    /// as "no tunnel, and the network just changed" on every report from a recovering network,
    /// which is how a give-up message appeared over a tunnel openconnect restored eight seconds
    /// later without any attempt of ours being made at all.
    private var isTunnelSelfHealing: Bool {
        if case .reconnecting = phase { return true }
        return false
    }

    /// Whether the openconnect this app is responsible for is still alive.
    private var isTunnelProcessAlive: Bool {
        if let runner { return runner.isRunning }
        if let adoptedPID { return TunnelAdoption.isRunning(pid: adoptedPID) }
        // Neither: nothing is holding a tunnel up, whatever the phase says.
        return false
    }

    /// The gateway's session is over, however healthy the device looks.
    ///
    /// The tunnel is torn down either way. Leaving it up is worse than closing it: it still holds
    /// the routes, including the default one, so every packet goes into a session the gateway has
    /// already dropped and the machine has no working network at all. That is the state this was
    /// reported from: "Connected", an assigned address, and nothing getting through.
    private func sessionExpired() {
        DiagnosticLog.write("watchdog: session expired")

        guard autoReconnect, userHasConnected else {
            teardownTunnelProcess()
            stopClock()
            phase = .failed(
                "The gateway session expired, so the tunnel was closed. Connect again to start a "
                    + "new session."
            )
            return
        }

        // The phase is left to `renew`, which moves it off `.connected` itself. Setting it here
        // first would change it before `isRenewing` was up, and the banner would call a renewal a
        // drop.
        renew(reason: Self.expiredReason)
    }

    /// openconnect is gone, so there is no tunnel behind the state.
    ///
    /// Nothing reports this on its own for an adopted tunnel: there is no child process and no
    /// output handler, so the phase would stay `.connected` until the app was restarted.
    private func tunnelProcessVanished() {
        DiagnosticLog.write("watchdog: openconnect is no longer running")

        let message = "The tunnel is gone: openconnect is no longer running."
        teardownTunnelProcess()
        stopClock()

        if autoReconnect, userHasConnected, scheduleRetryAfterFailure(reason: message) { return }
        phase = .failed(message)
    }

    private func cancelRenewal() {
        renewalTask?.cancel()
        renewalTask = nil
        isRetryScheduled = false
    }

    /// Watches for sleep and wake.
    ///
    /// This is the case the logs from a closed laptop lid show: openconnect's dead-peer detection
    /// fires, its own retries all fail with "Can't assign requested address" because the physical
    /// interface went away, and after its retry window it exits. A path change alone does not
    /// always arrive in time, so wake is handled explicitly.
    private func startSleepWakeObservers() {
        guard !isPreview, wakeObserver == nil else { return }

        // Only for the log. A gap in it reads as a hang unless it says the Mac was asleep.
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sleptAt = Date()
                DiagnosticLog.write("system: going to sleep")
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.logWake()
                self?.handleWake()
            }
        }
    }

    private func logWake() {
        let slept = sleptAt.map { " after \(Int(Date().timeIntervalSince($0)))s asleep" } ?? ""
        sleptAt = nil
        DiagnosticLog.write("system: woke\(slept)")
    }

    /// After waking, a tunnel that looks connected may be carrying nothing. Verify the interface
    /// is really there before trusting the state, and recover if it is not.
    private func handleWake() {
        guard autoReconnect, userHasConnected, !isAttemptInFlight else { return }

        // Give the network a moment to come back before judging it.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))

            // Off the main actor, for the same reason as the statistics: these are processes.
            let known = tunnel?.interface
            let address = tunnel?.assignedIP
            let exists = await Task.detached(priority: .userInitiated) {
                // No interface means openconnect is gone or its device was torn down.
                guard let interface = known ?? Self.interfaceOwning(address: address) else {
                    return false
                }
                return Self.interfaceExists(interface)
            }.value

            // Asked again, because the wait is long enough for an attempt to have started: without
            // this the wake started a second one over it.
            guard !isAttemptInFlight else { return }

            guard exists else {
                triggerReconnect()
                return
            }

            // The device survived, so let openconnect's own detection run; it will report a dead
            // peer if nothing is getting through, which lands us in .reconnecting.
            statsReader.reset()
            recoveredAt = SuspendingClock.now
        }
    }

    private var reconnectWatch: Task<Void, Never>?
    /// When the current reconnect began, and when the network came back or the Mac woke since.
    private var reconnectBegan = SuspendingClock.now
    private var recoveredAt: SuspendingClock.Instant?

    /// Looks at openconnect's own reconnect every second for as long as the phase says one is
    /// running, and replaces it when it has frozen (`OpenConnectRunner.silence`) or has not
    /// recovered soon enough after the network did.
    ///
    /// A look every second rather than a timer per event: the freeze is openconnect saying nothing,
    /// and a timer set off by something happening cannot catch nothing happening.
    private func watchReconnect() {
        // Not with automatic reconnecting off. Dialling is not this app's to decide then, and
        // closing the frozen tunnel would only put everything on the open network, with no block to
        // stop it. Try Again is on screen.
        guard !isPreview, autoReconnect, reconnectWatch == nil else { return }

        reconnectWatch = Task { @MainActor [weak self] in
            defer { self?.reconnectWatch = nil }
            while true {
                try? await Task.sleep(for: .seconds(1), clock: .suspending)
                guard let self, !Task.isCancelled, self.isTunnelSelfHealing else { return }

                let now = SuspendingClock.now
                // An adopted tunnel has no output to listen to, so it has been silent throughout.
                let silence = self.runner?.silence(at: now)
                    ?? self.reconnectBegan.duration(to: now) / .seconds(1)
                let sinceRecovery = self.recoveredAt.map { $0.duration(to: now) / .seconds(1) }
                guard !self.isRetryScheduled, self.policy.shouldTakeOverSelfHeal(
                    silence: silence,
                    isInHandshake: self.runner?.isInHandshake ?? false,
                    sinceRecovery: sinceRecovery,
                    isNetworkAvailable: self.isNetworkAvailable
                ) else { continue }

                DiagnosticLog.write(
                    "reconnect: openconnect silent for \(Int(silence))s"
                        + (sinceRecovery.map { ", \(Int($0))s after the network or the Mac came back" } ?? "")
                        + ", replacing it"
                )
                // Brings the sign-in window up when the sign-in needs somebody.
                self.renew(reason: Self.droppedReason)
                return
            }
        }
    }

    private nonisolated static func interfaceExists(_ name: String) -> Bool {
        BoundedProcess.run("/sbin/ifconfig", [name], timeout: 3)?.status == 0
    }

    /// Watches for the network coming back, so a laptop waking on a different Wi-Fi restores the
    /// tunnel instead of sitting silently disconnected.
    private func startNetworkMonitorIfNeeded() {
        guard pathMonitors.isEmpty, !isPreview else { return }

        // One monitor per kind of real adapter, each pinned to its own interface type. A monitor
        // on the default path counted the VPN's utun as the network, so with Wi-Fi gone it read
        // "satisfied" for most of a minute; one that merely excluded utun read "lost" the moment
        // a connect moved the default route onto the tunnel. A monitor with a required interface
        // type ignores the default route altogether and says only whether that adapter works.
        for type in [NWInterface.InterfaceType.wifi, .wiredEthernet, .cellular] {
            let monitor = NWPathMonitor(requiredInterfaceType: type)
            monitor.pathUpdateHandler = { [weak self] path in
                let up = path.status == .satisfied
                Task { @MainActor in self?.adapter(type, isUp: up) }
            }
            monitor.start(queue: DispatchQueue(label: "autoconnect.network"))
            pathMonitors.append(monitor)
        }
    }

    private var adaptersUp: [NWInterface.InterfaceType: Bool] = [:]
    private var lossConfirmation: Task<Void, Never>?

    private func adapter(_ type: NWInterface.InterfaceType, isUp: Bool) {
        adaptersUp[type] = isUp
        let available = adaptersUp.values.contains(true)

        if available {
            lossConfirmation?.cancel()
            lossConfirmation = nil
            applyNetwork(available: true)
            return
        }

        // A loss has to last a moment before it counts: adapters hand over (Wi-Fi to Ethernet,
        // a hotspot re-associating) with a gap of a few hundred milliseconds, and treating that
        // as a drop would put the block up over a network that never really went.
        guard lossConfirmation == nil, isNetworkAvailable else { return }
        lossConfirmation = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, !Task.isCancelled else { return }
            self.lossConfirmation = nil
            if !self.adaptersUp.values.contains(true) { self.applyNetwork(available: false) }
        }
    }

    private func applyNetwork(available: Bool) {
        if available != isNetworkAvailable {
            DiagnosticLog.write("network: \(available ? "back" : "lost")")
            networkChanged(available: available)
        }
        // Recorded whatever the decision below is: the retry ladder reads this to tell an
        // outage apart from a gateway that is refusing.
        isNetworkAvailable = available

        let shouldReconnect = policy.shouldReconnectOnNetworkChange(
            isNetworkAvailable: isNetworkAvailable,
            isTunnelUp: isConnected,
            wasConnectedBefore: userHasConnected,
            isAttemptInFlight: isAttemptInFlight,
            isTunnelSelfHealing: isTunnelSelfHealing
        )
        if shouldReconnect, autoReconnect { triggerReconnect() }
    }

    // MARK: - Disconnect

    func disconnect() {
        // Same reason as connect: a mock must not be able to tear down the real tunnel, which is
        // the user's actual network connection.
        guard !isPreview else {
            onPreviewConnectRequest?(false)
            return
        }

        // An explicit disconnect is an instruction, not a fault: cancel any pending retry and
        // clear the "user wanted this" flag so nothing dials back in behind their back.
        cancelRenewal()
        // A block that is up counts as a tunnel that was up: switching back on within the window
        // is a recovery, and its sign-in must happen behind the block again.
        if isConnected || killSwitchWanted { switchedOff = (.now, profile.id) }
        userHasConnected = false
        consecutiveFailures = 0
        // Whatever a renewal was doing, this supersedes it: the tunnel is going down and staying
        // down, which is worth reporting even if a renewal was mid-flight.
        isRenewing = false

        abandonAttempt()

        let stopError = teardownTunnelProcess()
        stopClock()

        // Switching off by hand is the user saying they want the internet back without the VPN,
        // so it lifts the block. Only after the teardown, which waits for a block that is going
        // up. Try Again and an off-and-on flip still keep it, which is what closed the old leak.
        if killSwitchWanted {
            DiagnosticLog.write("kill switch: unblock (switched off by hand)")
            killSwitchWanted = false
        }
        // Setting the phase lifts the block: `didSet` runs `updateKillSwitch`.
        phase = stopError.map(Phase.failed) ?? .idle
    }

    /// Dismisses a settled failure. `.retrying` is deliberately not dismissable: the X would have
    /// to either lie about what the app is doing or silently cancel the retries, and the switch
    /// beside it already turns them off honestly.
    func clearError() {
        if case .failed = phase { phase = .idle }
    }

    // MARK: - Network drops

    private static let networkDroppedReason = "The network connection dropped."

    /// Says so the moment the uplink goes, rather than when openconnect notices.
    ///
    /// A tunnel cannot carry anything without the adapter under it, so "Connected" is already
    /// untrue; moving to reconnecting here is also what puts the kill switch up before any app
    /// gets the chance to go out on its own when the network returns. openconnect's own
    /// reconnect still does the work, and its output moves the phase on from here.
    private func networkChanged(available: Bool) {
        if !available, case .connected(let tunnel) = phase {
            phase = .reconnecting(tunnel, reason: Self.networkDroppedReason)
            return
        }

        // Back again while openconnect is still reconnecting, for whatever reason: it has the
        // grace from here to recover, and is replaced if it has not.
        if available { recoveredAt = SuspendingClock.now }

        // Back again, and openconnect never noticed: a short outage can leave its connection
        // intact, in which case it prints nothing and the phase would stay "reconnecting" over
        // a tunnel that is fine. Give it a moment to speak, then trust its own state.
        guard available, case .reconnecting(_, let reason) = phase,
              reason == Self.networkDroppedReason
        else { return }
        let generation = runnerGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, self.runnerGeneration == generation,
                  case .reconnecting(_, let reason) = self.phase,
                  reason == Self.networkDroppedReason,
                  case .connected(let tunnel) = self.runner?.state
            else { return }

            // openconnect has said nothing, which is also what a tunnel does in the half minute
            // before it finds out that the network it ran on is gone. The route to the gateway says
            // it now: still by way of a router that is not on this network means a dead tunnel.
            let gateway = tunnel.gatewayEndpoint.flatMap { $0.split(separator: ":").first.map(String.init) }
            let isStranded = await Task.detached(priority: .userInitiated) {
                guard let gateway, case .stale = RoutePreflight.check(address: gateway) else { return false }
                return true
            }.value
            guard self.runnerGeneration == generation, self.isTunnelSelfHealing else { return }
            if isStranded {
                DiagnosticLog.write("network: back, but not the one the tunnel was on")
                self.triggerReconnect()
                return
            }

            DiagnosticLog.write("network: back, and the tunnel survived the outage")
            self.phase = .connected(tunnel)
        }
    }

    // MARK: - Kill switch

    private var killSwitchState: KillSwitch.State {
        switch phase {
        case .idle: return .idle
        case .connected(let tunnel):
            return tunnel.carriesDefaultRoute || hasRouteWaitEnded ? .connected : .settling
        case .failed: return .failed
        default: return .reconnecting
        }
    }

    /// True once a connected tunnel has had time to set its routes. One that carries only some of
    /// the traffic never reports a default route, so waiting for that line alone would block it
    /// for good.
    private var hasRouteWaitEnded = false
    private var routeWait: Task<Void, Never>?
    private static let routeWaitLimit: TimeInterval = 2

    private func waitForRoutes() {
        routeWait?.cancel()
        hasRouteWaitEnded = false
        guard !isPreview, phase.isConnectedPhase else { return }
        routeWait = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.routeWaitLimit))
            guard let self, !Task.isCancelled else { return }
            self.hasRouteWaitEnded = true
            self.updateKillSwitch()
        }
    }

    /// Makes the block match the phase. Called on every phase change and when the switch moves.
    private func updateKillSwitch(refresh: Bool = false) {
        guard !isPreview else { return }

        // Tied to reconnecting: with it off a drop just ends, and there is no gap to cover.
        let block = KillSwitch.shouldBlock(
            enabled: killSwitchEnabled && autoReconnect,
            hadTunnel: userHasConnected,
            isBlocking: killSwitchWanted,
            state: killSwitchState
        )

        // Logged only when the answer changes, with every input behind it, so a test of the
        // kill switch can be read back afterwards: why it blocked, or why it did not.
        if block != killSwitchWanted {
            DiagnosticLog.write(
                "kill switch: \(block ? "block" : "unblock") "
                    + "(switch \(killSwitchEnabled ? "on" : "off"), "
                    + "reconnect \(autoReconnect ? "on" : "off"), "
                    + "had tunnel \(userHasConnected ? "yes" : "no"), state \(killSwitchState))"
            )
        }

        if block {
            guard !killSwitchWanted || refresh else { return }
            killSwitchWanted = true
            // The panel line waits for the helper to confirm the block. It must never claim a
            // block that is not in place; the block itself goes up with no DNS on the way, so
            // the confirmation follows the drop by a fraction of a second.
            killSwitch.engage(hosts: killSwitchHosts) { [weak self] blocked in
                guard let self, self.killSwitchWanted else { return }
                self.isBlockingInternet = blocked
            }
        } else if killSwitchWanted || isBlockingInternet {
            killSwitchWanted = false
            killSwitch.release { [weak self] restored in
                guard let self, !self.killSwitchWanted else { return }
                if restored { self.isBlockingInternet = false }
            }
        }
    }

    /// For quitting: nothing will be left running to lift the block afterwards.
    func releaseKillSwitchNow() {
        guard !isPreview else { return }
        killSwitchWanted = false
        isBlockingInternet = false
        killSwitch.releaseNow()
    }

    /// The gateway and every host the sign-in has loaded from: the reconnect has to reach both.
    private var killSwitchHosts: [String] {
        let gateway = URLComponents(string: "https://\(profile.host)/")?.host ?? profile.host
        return [gateway.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))]
            + signInHosts(for: profile.id)
    }

    private func signInHosts(for id: UUID) -> [String] {
        let all = UserDefaults.standard.dictionary(forKey: Self.signInHostsKey) as? [String: [String]]
        return all?[id.uuidString] ?? []
    }

    private func rememberSignInHosts(_ seen: Set<String>) {
        var all = UserDefaults.standard.dictionary(forKey: Self.signInHostsKey) as? [String: [String]] ?? [:]
        let known = all[profile.id.uuidString] ?? []
        let merged = KillSwitch.mergeSignInHosts(known, seen.sorted())
        guard merged != known else { return }
        all[profile.id.uuidString] = merged
        UserDefaults.standard.set(all, forKey: Self.signInHostsKey)
    }

    // MARK: - Clock

    /// Redraws the countdown, and asks the watchdog whether the tunnel behind it is still real.
    private func startClock() {
        guard clockTask == nil else { return }
        clockTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.heartbeat))
                guard !Task.isCancelled, let self else { return }
                self.now = Date()
                self.checkTunnelHealth()
            }
        }
    }

    private func stopClock() {
        clockTask?.cancel()
        clockTask = nil
        setStatsPolling(false)
    }

    // MARK: - Statistics

    /// Sampling counters means spawning `netstat`, so it only runs while the statistics block is
    /// actually on screen. The view turns this on and off as it appears and disappears.
    func setStatsPolling(_ enabled: Bool) {
        // A preview's numbers are supplied by the playground, not read from the machine.
        guard !isPreview else { return }

        guard enabled else {
            statsTask?.cancel()
            statsTask = nil
            statsReader.reset()
            return
        }

        guard statsTask == nil, isConnected else { return }

        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sampleStats()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func sampleStats() async {
        guard case .connected(let sampled) = phase else { return }

        // Off the main actor: ifconfig and netstat are processes, each allowed seconds, and this
        // runs every three of them. Waited for on the main thread, every slow one was a beachball.
        let known = sampled.interface
        let address = sampled.assignedIP
        let (interface, output) = await Task.detached(priority: .utility) {
            // Fall back to the assigned address's interface when openconnect did not name one.
            let interface = known ?? Self.interfaceOwning(address: address)
            return (interface, interface.flatMap { TunnelStatsReader.readCounters(interface: $0) })
        }.value

        // Re-read: the tunnel may have changed or gone while the tools ran.
        guard !Task.isCancelled, let interface, case .connected(var tunnel) = phase else { return }

        tunnel.interface = interface
        guard let stats = statsReader.record(netstatOutput: output, interface: interface) else {
            return
        }

        tunnel.stats = stats
        now = Date()
        phase = .connected(tunnel)

        history.append(ThroughputSample(down: stats.rateIn, up: stats.rateOut))
        if history.count > Self.historyLength {
            history.removeFirst(history.count - Self.historyLength)
        }
    }

    /// Seeds a plausible-looking history, for the playground only.
    func setPreviewHistory(_ samples: [ThroughputSample]) {
        guard isPreview else { return }
        history = samples
    }

    /// Finds which `utun` device carries a given address, so stats work even when openconnect's
    /// output did not mention the device name.
    private nonisolated static func interfaceOwning(address: String?) -> String? {
        guard let address else { return nil }

        guard let output = BoundedProcess.run(
            "/sbin/ifconfig", [], capture: .standardOutput, timeout: 3
        )?.text else { return nil }

        var current: String?
        for line in output.split(separator: "\n") {
            if !line.hasPrefix("\t"), let name = line.split(separator: ":").first {
                current = String(name)
            }
            if line.contains(" \(address) ") || line.hasSuffix(" \(address)") {
                if let current, current.hasPrefix("utun") { return current }
            }
        }

        return nil
    }
}
