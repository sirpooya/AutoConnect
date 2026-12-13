import Foundation

/// Decides when a tunnel should be re-established, and refuses to do so in a loop.
///
/// Pure and synchronous, so the awkward cases (a gateway that rejects every attempt, a session
/// that has already expired, a network that flaps) are decided by tested logic rather than by
/// timers firing in the dark. It lives in the core module for exactly that reason: the decisions
/// are the part worth testing, and they must not need a running app to exercise.
public struct ReconnectPolicy {

    public init() {}

    /// How long before the session's hard expiry to renew. The gateway issues twelve hours, so a
    /// five minute lead is ample and keeps the renewal well clear of the cliff.
    public var lead: TimeInterval = 300

    /// Give up after this many consecutive failures that the gateway really caused.
    ///
    /// Only an attempt that reached the gateway and was turned away counts. An attempt that could
    /// not reach it at all (no network, offline, a timeout) says nothing about whether the gateway
    /// is willing, so it is retried for as long as it takes and never spends this budget. Without
    /// that rule a drop that outlasted the budget stopped the retries before the network was back.
    public var maxConsecutiveFailures = 5

    /// The pause between attempts. Fixed, never growing: checking a dead network every few
    /// seconds costs nothing, and a ladder that climbed to two minutes left the machine blocked
    /// behind a countdown long after the network had returned.
    public var retryInterval: TimeInterval = 3

    /// How long to let a returning network settle before attempting over it.
    ///
    /// A recovering network is reported several times over, as interfaces, addresses and DNS
    /// arrive separately. Attempting on the first of those reaches a path that is up but not yet
    /// usable; collapsing the burst into one attempt a few seconds later does not.
    public var networkSettleDelay: TimeInterval = 3

    /// How long openconnect gets to finish its own reconnect once the network is back or the Mac
    /// has woken, before a fresh session replaces it.
    ///
    /// A healthy reconnect is back in a second or two. One that started before a sleep can freeze
    /// and never speak again, with its host route to the gateway pointing into its own dead
    /// tunnel: that sat on "Reconnecting..." for four minutes over a working network until the
    /// user flipped the switch by hand.
    public var selfHealGrace: TimeInterval = 10

    /// Whether to stop waiting on openconnect's own reconnect and start a fresh session.
    ///
    /// Asked `selfHealGrace` after the network came back or the Mac woke.
    public func shouldTakeOverSelfHeal(
        isNetworkAvailable: Bool,
        isTunnelSelfHealing: Bool,
        wasConnectedBefore: Bool,
        isAttemptInFlight: Bool
    ) -> Bool {
        isNetworkAvailable && isTunnelSelfHealing && wasConnectedBefore && !isAttemptInFlight
    }

    public enum Decision: Equatable {
        /// Do nothing for now.
        case wait
        /// Reconnect immediately.
        case reconnectNow
        /// Reconnect after this delay.
        case reconnect(after: TimeInterval)
        /// Stop trying and tell the user.
        case giveUp(reason: String)
    }

    /// What a tunnel that claims to be connected actually looks like right now.
    ///
    /// The claim is openconnect's, and openconnect can be wrong in two directions. Its process can
    /// be gone, which nothing notices on its own for a tunnel adopted from a previous launch: there
    /// is no output handler watching it. And its session can expire underneath a device that is
    /// still up, which is the state that reads as "Connected" beside a countdown saying "expired"
    /// while nothing gets through.
    public enum Health: Equatable {
        /// Nothing to do.
        case healthy
        /// Inside the renewal lead. Still carrying traffic, but the session should be rebuilt now.
        case renewDue
        /// Past the gateway's expiry. The session is over whatever the tunnel device says, and the
        /// routes it still holds are why the machine has no working network at all.
        case expired
        /// openconnect is no longer running, so there is no tunnel behind the state.
        case processGone
    }

    /// Judges a tunnel that is nominally connected, for the watchdog that has to notice the two
    /// ways "connected" goes stale without anything reporting it.
    public func evaluateHealth(expiry: Date?, now: Date, isProcessAlive: Bool) -> Health {
        // First, because with no process there is nothing left to renew whatever the clock says.
        guard isProcessAlive else { return .processGone }
        guard let expiry else { return .healthy }

        let remaining = expiry.timeIntervalSince(now)
        if remaining <= 0 { return .expired }
        if remaining <= lead { return .renewDue }
        return .healthy
    }

    /// Should a connected tunnel be renewed yet?
    public func decideRenewal(expiry: Date?, now: Date) -> Decision {
        guard let expiry else { return .wait }

        let remaining = expiry.timeIntervalSince(now)
        if remaining <= 0 { return .reconnectNow }
        if remaining <= lead { return .reconnectNow }

        // Wake up just before the lead window opens.
        return .reconnect(after: remaining - lead)
    }

    /// What to do after a failed attempt.
    ///
    /// With no path at all this answers `.wait`: the network monitor starts the next attempt the
    /// moment there is something to attempt over. A gateway that could not be reached
    /// (`isUnreachable`) is tried again after `retryInterval`, indefinitely, and the caller does
    /// not count it. Only the rest count towards giving up.
    ///
    /// `lastFailure` is what the attempt that spent the final rung actually said. It leads the
    /// give-up message, because the count is not something anyone can act on and the cause is:
    /// a message that said only how many times it had failed is how a missing sudo rule spent
    /// six attempts and then reported nothing about sudo.
    public func decideAfterFailure(
        consecutiveFailures: Int,
        isNetworkAvailable: Bool = true,
        isUnreachable: Bool = false,
        lastFailure: String? = nil
    ) -> Decision {
        guard isNetworkAvailable else { return .wait }
        if isUnreachable { return .reconnect(after: retryInterval) }

        guard consecutiveFailures < maxConsecutiveFailures else {
            let cause = lastFailure?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !cause.isEmpty else {
                return .giveUp(
                    reason: "Reconnecting failed \(consecutiveFailures) times, so automatic "
                        + "retries have stopped. Connect manually when ready."
                )
            }

            return .giveUp(
                reason: cause + (cause.hasSuffix(".") ? " " : ". ")
                    + "Automatic retries stopped after \(consecutiveFailures) attempts."
            )
        }

        return .reconnect(after: retryInterval)
    }

    /// Whether a network change should trigger a reconnect.
    ///
    /// Only when the path is satisfied and the tunnel is down: reconnecting while a healthy tunnel
    /// is up would tear down a working connection for no reason.
    ///
    /// `isAttemptInFlight` is the other half of that. Bringing a tunnel down and up again *is* a
    /// network change, so a renewal's own teardown arrives here as one, with no tunnel up and a
    /// user who has connected before: every condition for starting another attempt on top of the
    /// one already running, which is how a renewal restarts itself until the failure count gives up.
    ///
    /// `isTunnelSelfHealing` is the third. openconnect retries on its own when a peer goes dead,
    /// and those retries usually succeed and keep the same session, so they are worth waiting out.
    /// Taking over from them here was the bug behind automatic retries stopping during a brief
    /// outage: the tunnel was not up, so every report from a recovering network read as a reason to
    /// start an attempt, and the budget ran out while openconnect was quietly fixing it anyway.
    /// When openconnect really does give up it exits, and that arrives as a failure of its own.
    public func shouldReconnectOnNetworkChange(
        isNetworkAvailable: Bool,
        isTunnelUp: Bool,
        wasConnectedBefore: Bool,
        isAttemptInFlight: Bool = false,
        isTunnelSelfHealing: Bool = false
    ) -> Bool {
        isNetworkAvailable
            && !isTunnelUp
            && !isAttemptInFlight
            && !isTunnelSelfHealing
            && wasConnectedBefore
    }
}
