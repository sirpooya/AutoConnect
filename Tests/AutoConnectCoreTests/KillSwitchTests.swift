import XCTest
@testable import AutoConnectCore

final class KillSwitchTests: XCTestCase {

    // MARK: - When

    private func blocks(
        enabled: Bool = true, hadTunnel: Bool = true, isBlocking: Bool = false,
        _ state: KillSwitch.State
    ) -> Bool {
        KillSwitch.shouldBlock(
            enabled: enabled, hadTunnel: hadTunnel, isBlocking: isBlocking, state: state
        )
    }

    func testBlocksOnlyInTheGapAfterATunnelExisted() {
        XCTAssertTrue(blocks(.reconnecting))
        XCTAssertTrue(blocks(.failed), "giving up is not the user agreeing to go out unprotected")
        XCTAssertFalse(blocks(.connected))
        XCTAssertFalse(blocks(.idle), "disconnecting a working tunnel never blocks")
    }

    func testFirstConnectAndSwitchedOffNeverBlock() {
        XCTAssertFalse(blocks(hadTunnel: false, .reconnecting))
        XCTAssertFalse(blocks(hadTunnel: false, .failed))
        XCTAssertFalse(blocks(enabled: false, .reconnecting))
    }

    /// The leak from a user's log: cancel a stuck reconnect, connect again, and everything went
    /// out around the VPN until the new tunnel was up.
    func testCancellingAndConnectingAgainKeepsTheBlockUntilTheTunnelIsBack() {
        var isBlocking = false
        func step(hadTunnel: Bool, _ state: KillSwitch.State) -> Bool {
            isBlocking = blocks(hadTunnel: hadTunnel, isBlocking: isBlocking, state)
            return isBlocking
        }
        XCTAssertTrue(step(hadTunnel: true, .reconnecting))
        XCTAssertTrue(step(hadTunnel: false, .idle), "cancelled")
        XCTAssertTrue(step(hadTunnel: false, .reconnecting), "connecting again")
        XCTAssertTrue(step(hadTunnel: false, .failed), "the gateway refused")
        XCTAssertTrue(step(hadTunnel: false, .idle), "error dismissed")
        XCTAssertFalse(step(hadTunnel: true, .connected))
        XCTAssertFalse(step(hadTunnel: false, .idle), "an ordinary disconnect afterwards")
    }

    /// "Connected" comes before the routes are in the tunnel, by fourteen seconds on one user's
    /// network. A block that is up holds until they are; one that is not is never started by it.
    func testTheBlockWaitsForTheRoutes() {
        XCTAssertTrue(blocks(isBlocking: true, .settling))
        XCTAssertFalse(blocks(isBlocking: false, .settling), "an ordinary connect is not a drop")
    }

    func testTurningItOffLiftsABlockInEveryState() {
        for state in [KillSwitch.State.idle, .reconnecting, .failed, .settling, .connected] {
            XCTAssertFalse(blocks(enabled: false, isBlocking: true, state), "\(state)")
        }
    }

    // MARK: - The ruleset

    func testRulesetLetsTheReconnectThroughAndRefusesTheRest() {
        let rules = KillSwitch.ruleset(allowing: ["203.0.113.7", "2001:db8::1"])
        let lines = rules.split(separator: "\n").map(String.init)

        XCTAssertEqual(lines.first, "pass quick on lo0 all no state")
        XCTAssertEqual(lines.last, "block return out quick all", "the block must come after every pass")
        XCTAssertFalse(
            rules.contains("block drop"),
            "a dropped attempt outlives the block and completes beside the VPN"
        )
        XCTAssertTrue(rules.contains("port 67"), "DHCP, or the network cannot come back")
        XCTAssertTrue(rules.contains("port 53"), "DNS, or the gateway cannot be found")
        XCTAssertTrue(rules.contains("pass out quick inet from any to { 203.0.113.7 }"))
        XCTAssertTrue(rules.contains("pass out quick inet6 from any to { 2001:db8::1 }"))
    }

    func testOnlyLiteralAddressesReachTheRuleset() {
        let rules = KillSwitch.ruleset(allowing: [
            "198.51.100.1", "198.51.100.1", "login.example.com", "1.2.3.4 } pass out all {", "",
        ])
        XCTAssertEqual(rules.components(separatedBy: "198.51.100.1").count, 2, "deduplicated")
        XCTAssertFalse(rules.contains("login.example.com"))
        XCTAssertFalse(rules.contains("pass out all"))
    }

    func testNoAllowedAddressesStillBlocks() {
        let rules = KillSwitch.ruleset(allowing: [])
        XCTAssertTrue(rules.hasSuffix("block return out quick all\n"))
    }

    // MARK: - Commands

    func testSudoRuleNamesExactlyTheCommandsTheAppRuns() {
        let rule = SetupCommands.sudoersRule(user: "ada", binaryPath: "/opt/homebrew/bin/openconnect")
        XCTAssertTrue(rule.contains("/sbin/pfctl -a com.apple/autoconnect -f -"))
        XCTAssertTrue(rule.contains("/sbin/pfctl -a com.apple/autoconnect -F all"))
        XCTAssertTrue(rule.contains("/sbin/pfctl -E"))
        XCTAssertTrue(rule.contains("/sbin/pfctl -X *"))
        XCTAssertEqual(
            ([KillSwitch.pfctl] + KillSwitch.loadArguments).joined(separator: " "),
            "/sbin/pfctl -a com.apple/autoconnect -f -"
        )
    }

    func testReadsTheTokenPfctlHandsBack() {
        let output = """
            No ALTQ support in kernel
            ALTQ related functions disabled
            pf enabled
            Token : 16413285437217839611
            """
        XCTAssertEqual(KillSwitch.enableToken(from: output), "16413285437217839611")
        XCTAssertNil(KillSwitch.enableToken(from: "pfctl: Operation not permitted"))
    }

    // MARK: - Sign-in hosts

    func testSignInHostsMergeAndStayBounded() {
        let merged = KillSwitch.mergeSignInHosts(
            ["login.example.com"],
            ["LOGIN.example.com", "cdn.example.net", "", "bad host", "localhost"]
        )
        XCTAssertEqual(merged, ["login.example.com", "cdn.example.net"])

        let many = (0..<100).map { "h\($0).example.com" }
        XCTAssertEqual(KillSwitch.mergeSignInHosts([], many).count, KillSwitch.maxSignInHosts)
    }
}
