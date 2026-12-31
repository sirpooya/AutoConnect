import AutoConnectCore
import Foundation
import Network

/// Keeps `PublicIP` current while the VPN is connected: the country the tunnel puts you in.
///
/// Looked up afresh on every connect, again when the network changes under the tunnel, and every
/// five minutes. Any other phase drops the answer, so the flag never shows without a tunnel.
@MainActor
final class PublicIPMonitor: ObservableObject {

    @Published private(set) var current: PublicIP?

    private let isPreview: Bool
    private var lookup: Task<Void, Never>?
    private var timer: Timer?
    private var pathMonitor: NWPathMonitor?
    private var lastPhaseSettled = false

    /// The answer is not wanted the instant a phase lands: routes and DNS are still moving for a
    /// second after openconnect says it is up, and after it goes down.
    private static let settleDelay: Duration = .seconds(1.5)
    private static let refreshInterval: TimeInterval = 5 * 60
    private nonisolated static let requestTimeout: TimeInterval = 6

    /// A preview copy never touches the network; it only shows what it was given.
    init(preview: PublicIP? = nil, isPreview: Bool = false) {
        self.isPreview = isPreview
        self.current = preview
    }

    func start() {
        guard !isPreview, pathMonitor == nil else { return }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.networkChanged() }
        }
        monitor.start(queue: DispatchQueue(label: "autoconnect.publicip"))
        pathMonitor = monitor

        timer = Timer.scheduledTimer(withTimeInterval: Self.refreshInterval, repeats: true) {
            [weak self] _ in
            Task { @MainActor in
                guard let self, self.lastPhaseSettled else { return }
                self.refresh(after: .zero)
            }
        }
    }

    /// Called for every phase the VPN moves through.
    func phaseChanged(_ phase: VPNController.Phase) {
        guard !isPreview else { return }
        // Only while connected: the flag says where the VPN puts you, so with no tunnel there is
        // nothing to show. Every connect looks it up again rather than trusting the last answer.
        let settled = phase.isConnectedPhase
        guard settled != lastPhaseSettled else { return }
        lastPhaseSettled = settled
        if settled {
            refresh(after: Self.settleDelay)
        } else {
            lookup?.cancel()
            current = nil
        }
    }

    private func networkChanged() {
        guard lastPhaseSettled else { return }
        refresh(after: Self.settleDelay)
    }

    private func refresh(after delay: Duration) {
        lookup?.cancel()
        lookup = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            let found = await Self.fetch()
            guard !Task.isCancelled, let self else { return }
            self.current = found
        }
    }

    /// Each source in turn, first answer wins. No cookies, no cache, nothing kept between calls.
    private nonisolated static func fetch() async -> PublicIP? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        for source in PublicIP.Source.allCases {
            if Task.isCancelled { return nil }
            var request = URLRequest(url: source.url)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let found = source.parse(data)
            else { continue }
            return found
        }
        return nil
    }
}
