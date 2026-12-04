import XCTest
@testable import AutoConnectCore

final class KillSwitchTests: XCTestCase {

    // MARK: - When

    func testBlocksOnlyInTheGapAfterATunnelExisted() {
        XCTAssertTrue(KillSwitch.shouldBlock(enabled: true, hadTunnel: true, state: .reconnecting))
        XCTAssertTrue(KillSwitch.shouldBlock(enabled: true, hadTunnel: true, state: .failed),
                      "giving up is not the user agreeing to go out unprotected")
        XCTAssertFalse(KillSwitch.shouldBlock(enabled: true, hadTunnel: true, state: .connected))
        XCTAssertFalse(KillSwitch.shouldBlock(enabled: true, hadTunnel: true, state: .idle))
    }

    func testFirstConnectAndSwitchedOffNeverBlock() {
        XCTAssertFalse(KillSwitch.shouldBlock(enabled: true, hadTunnel: false, state: .reconnecting))
        XCTAssertFalse(KillSwitch.shouldBlock(enabled: true, hadTunnel: false, state: .failed))
        XCTAssertFalse(KillSwitch.shouldBlock(enabled: false, hadTunnel: true, state: .reconnecting))
    }

    // MARK: - The ruleset

    func testRulesetLetsTheReconnectThroughAndDropsTheRest() {
        let rules = KillSwitch.ruleset(allowing: ["203.0.113.7", "2001:db8::1"])
        let lines = rules.split(separator: "\n").map(String.init)

        XCTAssertEqual(lines.first, "pass out quick on lo0 all")
        XCTAssertEqual(lines.last, "block drop out quick all", "the drop must come after every pass")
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
        XCTAssertTrue(rules.hasSuffix("block drop out quick all\n"))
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
