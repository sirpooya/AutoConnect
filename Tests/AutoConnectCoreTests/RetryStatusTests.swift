import XCTest

@testable import AutoConnectCore

final class RetryStatusTests: XCTestCase {

    /// No countdown: attempts come every few seconds, and a timer only made the app look like it
    /// was waiting on itself.
    func testRetryingHasNoCountdown() {
        XCTAssertEqual(RetryStatus().statusText, "Retrying...")
    }

    /// The case in the bug report: no path at all. The row names the network, the thing the user
    /// can actually fix.
    func testWaitingForNetworkNamesTheNetwork() {
        XCTAssertEqual(RetryStatus(isWaitingForNetwork: true).statusText, "Waiting for network...")
    }

    /// The detail line is the reason alone. No "Attempt 2 of 13": an unreachable gateway never
    /// runs out of attempts, so a count implied a limit that is not there.
    func testDetailIsTheReason() {
        XCTAssertEqual(
            RetryStatus(reason: "The Internet connection appears to be offline.").detailText,
            "The Internet connection appears to be offline."
        )
    }

    /// A tunnel that simply stopped does not always say why, and an empty row reads as a bug.
    func testDetailIsAbsentWithoutAReason() {
        XCTAssertNil(RetryStatus(reason: nil).detailText)
        XCTAssertNil(RetryStatus(reason: "  ").detailText)
    }
}
