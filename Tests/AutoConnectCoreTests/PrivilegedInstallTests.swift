import XCTest
@testable import AutoConnectCore

final class PrivilegedInstallTests: XCTestCase {
    func testRootCommandInstallsRootOwnedAndValidatesTheRule() {
        let command = PrivilegedInstall.rootCommand(staging: "/tmp/stage")
        XCTAssertTrue(command.contains("-o root -g wheel -m 755 '/tmp/stage'/openconnect '/Library/PrivilegedHelperTools/AutoConnect/openconnect'"))
        XCTAssertTrue(command.contains("/usr/sbin/visudo -cf"))
        // The rule only takes effect after it validates.
        let visudo = command.range(of: "visudo")!.lowerBound
        let move = command.range(of: "/bin/mv -f")!.lowerBound
        XCTAssertLessThan(visudo, move)
    }

    func testAppleScriptEscapesQuotesAndBackslashes() {
        let script = PrivilegedInstall.appleScript(staging: "/tmp/a\"b")
        XCTAssertTrue(script.hasPrefix("do shell script \""))
        XCTAssertTrue(script.hasSuffix("\" with administrator privileges"))
        XCTAssertTrue(script.contains("a\\\"b"))
    }

    func testQuotedPathCannotBreakOut() {
        XCTAssertEqual(PrivilegedInstall.quoted("/a'b"), "'/a'\\''b'")
    }

    func testSudoRuleCoversTheInstalledEngineAndNothingInTheBundle() {
        let rule = SetupCommands.sudoersRule(user: "ada", binaryPath: PrivilegedInstall.openconnectPath)
        XCTAssertTrue(rule.contains("/Library/PrivilegedHelperTools/AutoConnect/openconnect"))
        XCTAssertTrue(rule.contains("/sbin/route -n delete -host *"))
        XCTAssertFalse(rule.contains(".app/"))
    }

    func testPersistentDNSStepIsDisabledAndTheRestKept() {
        let script = """
            \t\t\t\tscutil >/dev/null 2>&1 <<-EOF
            \t\t\t\tACTIVE_INTERFACE=`route -n get default | grep interface | awk '{print $2}'`
            \t\t\t\tACTIVE_NETWORK_SERVICE=`networksetup -listnetworkserviceorder | head -n 1`
            \t\t\t\tnetworksetup -setdnsservers "$ACTIVE_NETWORK_SERVICE" $INTERNAL_IP4_DNS
            \t\t\t\t;;
            """
        let result = PrivilegedInstall.withoutPersistentDNS(script)
        XCTAssertFalse(result.contains("-setdnsservers \""))
        XCTAssertFalse(result.contains("ACTIVE_INTERFACE="))
        XCTAssertTrue(result.contains("scutil >/dev/null"))
        XCTAssertEqual(result.components(separatedBy: "\n").count, script.components(separatedBy: "\n").count)
    }
}
