import XCTest

@testable import AutoConnectCore

final class ReconnectPolicyTests: XCTestCase {

    private let policy = ReconnectPolicy()
    private let now = Date(timeIntervalSince1970: 1_776_000_000)

    // MARK: - Renewal

    func testNoExpiryMeansNothingToDo() {
        XCTAssertEqual(policy.decideRenewal(expiry: nil, now: now), .wait)
    }

    /// A twelve-hour session should schedule a wake-up just before the lead window, not renew now.
    func testFullSessionSchedulesLateWakeUp() {
        let expiry = now.addingTimeInterval(12 * 3600)

        XCTAssertEqual(
            policy.decideRenewal(expiry: expiry, now: now),
            .reconnect(after: 12 * 3600 - 300)
        )
    }

    func testInsideLeadWindowRenewsImmediately() {
        XCTAssertEqual(
            policy.decideRenewal(expiry: now.addingTimeInterval(299), now: now),
            .reconnectNow
        )
        XCTAssertEqual(
            policy.decideRenewal(expiry: now.addingTimeInterval(300), now: now),
            .reconnectNow
        )
    }

    /// An already-expired session must renew rather than schedule a negative delay, which would
    /// otherwise fire instantly in a loop.
    func testExpiredSessionRenewsImmediately() {
        XCTAssertEqual(
            policy.decideRenewal(expiry: now.addingTimeInterval(-3600), now: now),
            .reconnectNow
        )
    }

    // MARK: - Retrying

    /// A fixed, short pause. The doubling ladder climbed to two minutes and showed it as a
    /// countdown, which left the machine blocked long after the network was back.
    func testRetriesAtAFixedShortInterval() {
        for failures in 1..<policy.maxConsecutiveFailures {
            XCTAssertEqual(
                policy.decideAfterFailure(consecutiveFailures: failures),
                .reconnect(after: policy.retryInterval)
            )
        }
        XCTAssertLessThanOrEqual(policy.retryInterval, 5)
    }

    /// The point of a cap: a gateway that keeps refusing must not be retried forever.
    func testGivesUpAfterRepeatedFailures() {
        let decision = policy.decideAfterFailure(
            consecutiveFailures: policy.maxConsecutiveFailures
        )
        guard case .giveUp(let reason) = decision else {
            return XCTFail("expected giveUp")
        }
        XCTAssertTrue(reason.contains("Connect manually"), reason)
    }

    /// The reported bug: "Attempt 2 of 13 · The Internet connection appears to be offline."
    /// A gateway that could not be reached is retried however long the outage lasts, even past
    /// the count that would give up on a refusal.
    func testAnUnreachableGatewayIsNeverGivenUpOn() {
        XCTAssertEqual(
            policy.decideAfterFailure(
                consecutiveFailures: policy.maxConsecutiveFailures + 50,
                failure: .unreachable
            ),
            .reconnect(after: policy.retryInterval)
        )
    }

    /// Nobody at the desk is not a gateway refusing, and nor is a page that would not load. Five
    /// unanswered windows in a row ended the retries.
    func testAnUnfinishedSignInIsNeverGivenUpOn() {
        XCTAssertEqual(
            policy.decideAfterFailure(
                consecutiveFailures: policy.maxConsecutiveFailures + 50,
                failure: .unfinished
            ),
            .reconnect(after: policy.retryInterval)
        )
    }

    /// The cause leads the give-up message. Reported from a user whose connects failed six times
    /// over and whose only evidence was "Reconnecting failed 6 times": the sentence that could
    /// have told them what to fix was replaced by a count of how often it had not been told.
    func testGivingUpLeadsWithTheCauseWhenThereIsOne() {
        let decision = policy.decideAfterFailure(
            consecutiveFailures: policy.maxConsecutiveFailures,
            lastFailure: "sudo refused: no passwordless rule covers /opt/homebrew/bin/openconnect."
        )
        guard case .giveUp(let reason) = decision else {
            return XCTFail("expected giveUp")
        }
        XCTAssertTrue(reason.hasPrefix("sudo refused"), reason)
        XCTAssertTrue(reason.contains("stopped after \(policy.maxConsecutiveFailures)"), reason)
    }

    /// A cause that does not end in a full stop still reads as a sentence.
    func testGivingUpPunctuatesACauseThatDoesNotEndItself() {
        let decision = policy.decideAfterFailure(
            consecutiveFailures: policy.maxConsecutiveFailures,
            lastFailure: "The gateway could not be reached"
        )
        guard case .giveUp(let reason) = decision else {
            return XCTFail("expected giveUp")
        }
        XCTAssertTrue(reason.hasPrefix("The gateway could not be reached. Automatic"), reason)
    }

    /// A blank cause is not a cause. The original wording stands rather than a stray full stop
    /// being printed where a sentence was expected.
    func testGivingUpFallsBackWhenThereIsNoCause() {
        for blank in [nil, "", "   \n "] as [String?] {
            guard case .giveUp(let reason) = policy.decideAfterFailure(
                consecutiveFailures: policy.maxConsecutiveFailures,
                lastFailure: blank
            ) else {
                return XCTFail("expected giveUp")
            }
            XCTAssertTrue(reason.contains("Connect manually"), reason)
        }
    }

    /// With no path at all nothing is scheduled: the network monitor starts the next attempt.
    func testAFailureWithNoNetworkWaitsForTheNetwork() {
        XCTAssertEqual(
            policy.decideAfterFailure(consecutiveFailures: 1, isNetworkAvailable: false),
            .wait
        )
        XCTAssertEqual(
            policy.decideAfterFailure(
                consecutiveFailures: policy.maxConsecutiveFailures,
                isNetworkAvailable: false
            ),
            .wait
        )
    }

    // MARK: - What counts as unreachable

    func testOfflineAndTimeoutsAreUnreachable() {
        for code in [URLError.Code.notConnectedToInternet, .timedOut, .cannotFindHost,
                     .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed] {
            XCTAssertTrue(GatewayClient.ClientError.transport(URLError(code)).isUnreachable, "\(code)")
        }
    }

    /// A gateway that answered is not unreachable, whatever it said.
    func testAnAnswerIsNotUnreachable() {
        XCTAssertFalse(GatewayClient.ClientError.httpStatus(503).isUnreachable)
        XCTAssertFalse(GatewayClient.ClientError.wrongResponseKind("x").isUnreachable)
        XCTAssertFalse(
            GatewayClient.ClientError.transport(URLError(.serverCertificateUntrusted)).isUnreachable
        )
        XCTAssertFalse(
            GatewayClient.ClientError.certificateRejected(expected: "a", actual: nil).isUnreachable
        )
    }

    // MARK: - Health of a tunnel that claims to be connected

    /// The case this was written for: a session past its expiry while openconnect is still running
    /// and the panel still says "Connected".
    func testExpiredSessionIsNotHealthyEvenWithALiveProcess() {
        XCTAssertEqual(
            policy.evaluateHealth(
                expiry: now.addingTimeInterval(-60),
                now: now,
                isProcessAlive: true
            ),
            .expired
        )
    }

    /// Exactly at expiry counts as expired: the gateway has already stopped honouring it.
    func testExpiryBoundaryCountsAsExpired() {
        XCTAssertEqual(
            policy.evaluateHealth(expiry: now, now: now, isProcessAlive: true),
            .expired
        )
    }

    func testInsideTheLeadIsRenewDue() {
        XCTAssertEqual(
            policy.evaluateHealth(
                expiry: now.addingTimeInterval(120),
                now: now,
                isProcessAlive: true
            ),
            .renewDue
        )
    }

    func testAFullSessionIsHealthy() {
        XCTAssertEqual(
            policy.evaluateHealth(
                expiry: now.addingTimeInterval(11 * 3600),
                now: now,
                isProcessAlive: true
            ),
            .healthy
        )
    }

    /// A missing process is the verdict whatever the clock says: there is nothing left to renew.
    func testAMissingProcessOutranksTheClock() {
        for expiry in [now.addingTimeInterval(11 * 3600), now.addingTimeInterval(-11 * 3600), nil] {
            XCTAssertEqual(
                policy.evaluateHealth(expiry: expiry, now: now, isProcessAlive: false),
                .processGone
            )
        }
    }

    /// A tunnel openconnect never gave an expiry for is healthy while its process lives. Guessing
    /// otherwise would tear down a working connection on no evidence at all.
    func testNoExpiryIsHealthyWhileTheProcessLives() {
        XCTAssertEqual(
            policy.evaluateHealth(expiry: nil, now: now, isProcessAlive: true),
            .healthy
        )
    }

    // MARK: - Network changes

    private func takesOver(
        silence: TimeInterval, inHandshake: Bool = true, sinceRecovery: TimeInterval? = nil,
        network: Bool = true
    ) -> Bool {
        policy.shouldTakeOverSelfHeal(
            silence: silence, isInHandshake: inHandshake, sinceRecovery: sinceRecovery,
            isNetworkAvailable: network
        )
    }

    /// Frozen in a handshake with nothing to set a timer off: no wake, no network change. That is
    /// how a user was left on "Reconnecting..." until they cancelled by hand.
    func testReplacesAReconnectFrozenInTheHandshake() {
        XCTAssertFalse(takesOver(silence: policy.handshakeLimit - 1))
        XCTAssertTrue(takesOver(silence: policy.handshakeLimit))
        XCTAssertLessThanOrEqual(policy.handshakeLimit, 20)
    }

    /// Waiting for the network is not frozen. These are the reconnects in a user's log that came
    /// back by themselves; cutting the first three short would have cost a typed password each.
    func testGivesAQuietReconnectTimeToHeal() {
        for healedAfter in [19.3, 30.7, 35.8] {
            XCTAssertFalse(takesOver(silence: healedAfter, inHandshake: false), "\(healedAfter)s")
        }
        XCTAssertTrue(takesOver(silence: policy.silenceLimit, inHandshake: false))
    }

    /// Still "reconnecting" over a working network after a sleep or an outage, however chatty.
    func testReplacesAReconnectThatDidNotRecoverWithTheNetwork() {
        XCTAssertFalse(takesOver(silence: 0, sinceRecovery: policy.selfHealGrace - 1))
        XCTAssertTrue(takesOver(silence: 0, sinceRecovery: policy.selfHealGrace))
    }

    /// With no network a fresh session would fail too, so openconnect is left to it.
    func testLeavesAReconnectAloneWhileTheNetworkIsDown() {
        XCTAssertFalse(takesOver(silence: 600, sinceRecovery: 600, network: false))
    }

    // MARK: - A sign-in page that never appears

    func testASignInPageIsOnlyStalledOnceItHasHadLongEnough() {
        XCTAssertFalse(policy.isPageStalled(hasStarted: false, quiet: 5))
        XCTAssertTrue(policy.isPageStalled(hasStarted: false, quiet: policy.pageStartLimit))

        // The slowest sign-in on record that still worked went quiet for 28 seconds.
        XCTAssertFalse(policy.isPageStalled(hasStarted: true, quiet: 28))
        XCTAssertTrue(policy.isPageStalled(hasStarted: true, quiet: policy.pageQuietLimit))
    }

    func testAPageThatCouldNotBeReachedIsUnreachable() {
        XCTAssertTrue(GatewayClient.ClientError.isUnreachable(
            NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)
        ))
        XCTAssertFalse(GatewayClient.ClientError.isUnreachable(
            NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted)
        ))
    }

    /// The important negative case: never tear down a healthy tunnel because Wi-Fi blinked.
    func testDoesNotReconnectWhileTunnelIsUp() {
        XCTAssertFalse(
            policy.shouldReconnectOnNetworkChange(
                isNetworkAvailable: true,
                isTunnelUp: true,
                wasConnectedBefore: true
            )
        )
    }

    func testReconnectsWhenNetworkReturnsAndTunnelIsDown() {
        XCTAssertTrue(
            policy.shouldReconnectOnNetworkChange(
                isNetworkAvailable: true,
                isTunnelUp: false,
                wasConnectedBefore: true
            )
        )
    }

    /// Never connect on a network change if the user never connected in the first place: the app
    /// must not dial the VPN on its own initiative.
    func testDoesNotConnectUnbidden() {
        XCTAssertFalse(
            policy.shouldReconnectOnNetworkChange(
                isNetworkAvailable: true,
                isTunnelUp: false,
                wasConnectedBefore: false
            )
        )
    }

    /// A renewal takes the tunnel down and puts it back, and that is itself a network change. It
    /// must not be read as one more reason to start another attempt.
    func testDoesNotReconnectWhileAnAttemptIsAlreadyRunning() {
        XCTAssertFalse(
            policy.shouldReconnectOnNetworkChange(
                isNetworkAvailable: true,
                isTunnelUp: false,
                wasConnectedBefore: true,
                isAttemptInFlight: true
            )
        )
    }

    /// openconnect retries on its own, and those retries keep the session. Reading its recovery as
    /// "no tunnel, and the network just changed" is what raised a give-up message over a tunnel it
    /// restored seconds later, having made no attempt of our own at all.
    func testDoesNotTakeOverWhileOpenConnectIsRecoveringItself() {
        XCTAssertFalse(
            policy.shouldReconnectOnNetworkChange(
                isNetworkAvailable: true,
                isTunnelUp: false,
                wasConnectedBefore: true,
                isTunnelSelfHealing: true
            )
        )
    }

    func testDoesNotReconnectWithoutNetwork() {
        XCTAssertFalse(
            policy.shouldReconnectOnNetworkChange(
                isNetworkAvailable: false,
                isTunnelUp: false,
                wasConnectedBefore: true
            )
        )
    }
}
