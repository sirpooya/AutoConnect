import Foundation

/// What the panel says while the app is between automatic attempts.
///
/// This exists because "down but still trying" had no state of its own. `Phase.reconnecting`
/// carries a live tunnel, so it only covers openconnect healing a tunnel that is still there;
/// once the tunnel was gone the app fell back to `.failed`, which is a settled state by design:
/// red dot, no shimmer, an error with a dismiss button.
///
/// There is no countdown and no attempt count. Attempts come every few seconds and an
/// unreachable gateway never runs out of them, so a timer only made the app look like it was
/// waiting on itself, and a count implied a limit the user would hit. Pure and here rather than
/// in the view so the wording is tested, the same reason `StatusNotificationPolicy` lives here.
public struct RetryStatus: Equatable, Sendable {

    /// True when there is no path to attempt over. Nothing is scheduled in that case: the network
    /// monitor starts the next attempt the moment one appears.
    public var isWaitingForNetwork: Bool

    /// Why the last attempt ended, shown under the status. Optional because a tunnel that simply
    /// stopped does not always say.
    public var reason: String?

    public init(isWaitingForNetwork: Bool = false, reason: String? = nil) {
        self.isWaitingForNetwork = isWaitingForNetwork
        self.reason = reason
    }

    /// The status line, in place of `Phase.label`. Offline wins: it names the thing the user can
    /// actually fix.
    public var statusText: String {
        isWaitingForNetwork ? "Waiting for network..." : "Retrying..."
    }

    /// The line under it: the reason, or nil when there is none to give.
    public var detailText: String? {
        guard let reason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return reason
    }
}
