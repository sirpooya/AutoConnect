import XCTest
@testable import AutoConnectCore

/// The sample lines here are copied verbatim from the successful connect on 2026-08-13, so the
/// parser is tested against real openconnect output rather than a guess at its format.
final class OpenConnectRunnerTests: XCTestCase {

    typealias Event = OpenConnectRunner.OutputEvent

    func testParsesAssignedAddress() {
        let line = "Configured as 10.250.232.188, with SSL connected and DTLS connected"
        XCTAssertEqual(Event.parse(line: line), .assignedAddress("10.250.232.188"))
    }

    func testParsesAssignedAddressWithoutDTLS() {
        let line = "Configured as 10.250.232.188, with SSL connected and DTLS in progress"
        XCTAssertEqual(Event.parse(line: line), .assignedAddress("10.250.232.188"))
    }

    func testParsesSessionExpiry() throws {
        let line = "Session authentication will expire at Fri, 14 Aug 2026 10:30:25 +0330"

        guard case .sessionExpiry(let date) = try XCTUnwrap(Event.parse(line: line)) else {
            return XCTFail("expected a sessionExpiry event")
        }

        // 10:30:25 at +0330 is 07:00:25 UTC.
        var components = DateComponents()
        components.year = 2026
        components.month = 8
        components.day = 14
        components.hour = 7
        components.minute = 0
        components.second = 25
        components.timeZone = TimeZone(identifier: "UTC")

        let expected = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: components))
        XCTAssertEqual(date.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 1)
    }

    func testParsesDTLSEstablished() {
        let line = "Established DTLS connection (using GnuTLS). "
            + "Ciphersuite (DTLS1.2)-(DHE-CUSTOM)-(AES-256-CBC)-(SHA1)."
        XCTAssertEqual(Event.parse(line: line), .dtlsEstablished)
    }

    func testParsesCSTPConnected() {
        XCTAssertEqual(Event.parse(line: "CSTP connected. DPD 30, Keepalive 20"), .connected)
    }

    /// A real mismatch, in openconnect's own words.
    func testParsesCertificateRejection() {
        XCTAssertEqual(
            Event.parse(line: "Server certificate does not match expected fingerprint"),
            .certificateRejected
        )
        XCTAssertEqual(
            Event.parse(line: "Server certificate mismatch"),
            .certificateRejected
        )
    }

    /// The line every privately signed gateway produces on a perfectly good connect. Treating it
    /// as a rejection made a successful connect flash a certificate error on its way to Connected.
    func testUntrustedSignerIsNotARejection() {
        XCTAssertNil(Event.parse(line: "Server certificate verify failed: signer not found"))
    }

    func testParsesAuthenticationFailure() {
        XCTAssertEqual(Event.parse(line: "Login failed."), .authenticationFailed)
        XCTAssertEqual(Event.parse(line: "Cookie was rejected by server; exiting."), .authenticationFailed)
        XCTAssertEqual(Event.parse(line: "Failed to complete authentication"), .authenticationFailed)
    }

    /// Route and DNS chatter, and the harmless vpnc-script noise, must not be mistaken for state.
    func testIgnoresIrrelevantLines() {
        // "Connected to <ip>:<port>" is deliberately absent: it is now parsed as the gateway
        // endpoint. See OpenConnectDetailParsingTests.
        let noise = [
            "POST https://MFA-VPN.DKservices.ir:28015/",
            "Got CONNECT response: HTTP/1.1 200 OK",
            " is not a recognized network service.",
            "** Error: The parameters were not valid.",
            "",
        ]

        for line in noise {
            XCTAssertNil(Event.parse(line: line), "should ignore: \(line)")
        }
    }

    /// A malformed expiry date must yield nothing rather than a wrong date.
    func testUnparseableExpiryIsIgnored() {
        XCTAssertNil(Event.parse(line: "Session authentication will expire at soon-ish"))
    }

    // MARK: - Argument construction

    func testArgumentsImpersonateAnyConnectAndPinTheCertificate() {
        let arguments = OpenConnectRunner.arguments(
            profile: .example,
            serverCertHash: "AA46A448019A03FFDAF8803558C9B19CE77B951B"
        )

        XCTAssertEqual(arguments.first, "/opt/homebrew/bin/openconnect")
        XCTAssertEqual(arguments.last, "https://vpn.example.com:443/")
        XCTAssertTrue(arguments.contains("--cookie-on-stdin"))
        XCTAssertTrue(arguments.contains("AnyConnect Linux_64 4.7.00136"))

        let certIndex = try? XCTUnwrap(arguments.firstIndex(of: "--servercert"))
        XCTAssertEqual(arguments[(certIndex ?? 0) + 1], "AA46A448019A03FFDAF8803558C9B19CE77B951B")
    }

    /// The session token must never appear in the argument list, since that is world-readable
    /// through the process table.
    func testArgumentsNeverContainTheSessionToken() {
        let arguments = OpenConnectRunner.arguments(
            profile: .example,
            serverCertHash: "HASH"
        )

        XCTAssertFalse(arguments.contains { $0.contains("--cookie=") })
        XCTAssertTrue(arguments.contains("--cookie-on-stdin"))
    }

    func testArgumentsIncludeVPNCScriptWhenConfigured() {
        let arguments = OpenConnectRunner.arguments(profile: .example, serverCertHash: "H")

        let scriptIndex = try? XCTUnwrap(arguments.firstIndex(of: "--script"))
        XCTAssertEqual(arguments[(scriptIndex ?? 0) + 1], "/opt/homebrew/etc/vpnc/vpnc-script")
    }

    func testArgumentsOmitScriptWhenNotConfigured() {
        var profile = VPNProfile.example
        profile.vpncScriptPath = nil

        let arguments = OpenConnectRunner.arguments(profile: profile, serverCertHash: "H")
        XCTAssertFalse(arguments.contains("--script"))
    }

    /// Safety property: the app must be able to identify its own openconnect process, because a
    /// user may have an unrelated openconnect running in a terminal.
    func testArgumentsCarryThePIDFileMarker() {
        let arguments = OpenConnectRunner.arguments(profile: .example, serverCertHash: "H")

        let markerIndex = try? XCTUnwrap(arguments.firstIndex(of: "--pid-file"))
        XCTAssertEqual(arguments[(markerIndex ?? 0) + 1], OpenConnectRunner.pidFilePath)
    }

    /// The critical one: shutdown must target this app's marker and never the bare process name,
    /// or it would kill a user's own openconnect session too.
    func testShutdownTargetsOnlyThisAppsProcess() {
        let arguments = OpenConnectRunner.shutdownArguments()

        XCTAssertEqual(arguments, ["/usr/bin/pkill", "-INT", "-f", "/tmp/autoconnect-openconnect.pid"])

        // A pattern of just "openconnect" would match every openconnect on the machine.
        XCTAssertFalse(arguments.contains("openconnect"))
        XCTAssertTrue(arguments.last?.contains("autoconnect") == true)
    }

    // MARK: - Losing the tunnel

    /// Lines captured from a real session that died when the laptop lid closed. Before these were
    /// parsed, the UI kept claiming "Connected" for the whole five minutes openconnect spent
    /// failing to reconnect, which is the worst possible thing for a status display to do.
    func testParsesALostTunnel() {
        for line in [
            "CSTP Dead Peer Detection detected dead peer!",
            "Read error on TLS session: 5",
            "Write error on TLS session: 5",
        ] {
            XCTAssertEqual(Event.parse(line: line), .peerDead, line)
        }
    }

    /// Losing the UDP channel alone is not losing the tunnel: openconnect carries on over TLS. Read
    /// as a lost tunnel it left "Reconnecting..." up for good, since nothing else was coming.
    func testLosingOnlyTheUDPChannelKeepsTheTunnelConnected() {
        XCTAssertEqual(Event.parse(line: "DTLS Dead Peer Detection detected dead peer!"), .dtlsLost)
        XCTAssertNil(Event.parse(line: "Write error on DTLS session: 5"))

        let runner = connectedRunner()
        say("DTLS Dead Peer Detection detected dead peer!", to: runner)
        guard case .connected(let tunnel) = runner.state else {
            return XCTFail("expected connected, got \(runner.state)")
        }
        XCTAssertFalse(tunnel.usingDTLS)
    }

    /// From a user's log, on a network that blocks UDP: "CSTP connected" at 11:57:37, the address
    /// and the routes at 11:57:52. For those fourteen seconds nothing used the tunnel.
    func testAFirstConnectIsNotConnectedUntilItHasAnAddress() {
        let runner = OpenConnectRunner()
        runner.starting()
        say("SSL negotiation with mfa-vpn.example.com", to: runner)
        say("CSTP connected. DPD 30, Keepalive 20", to: runner)
        say("DTLS handshake failed: 2", to: runner)
        XCTAssertEqual(runner.state, .connecting)

        say("Configured as 10.250.230.21, with SSL connected and DTLS in progress", to: runner)
        guard case .connected(let tunnel) = runner.state else {
            return XCTFail("expected connected, got \(runner.state)")
        }
        XCTAssertFalse(tunnel.carriesDefaultRoute)

        say("add net default: gateway 10.250.230.21", to: runner)
        guard case .connected(let routed) = runner.state else { return XCTFail("still connected") }
        XCTAssertTrue(routed.carriesDefaultRoute)
    }

    // MARK: - Freezing

    private func say(_ line: String, to runner: OpenConnectRunner) {
        runner.receive(Data((line + "\n").utf8))
    }

    private func connectedRunner() -> OpenConnectRunner {
        let runner = OpenConnectRunner()
        runner.starting()
        for line in [
            "Connected to 203.0.113.7:28015",
            "SSL negotiation with mfa-vpn.example.com",
            "CSTP connected. DPD 30, Keepalive 20",
            "Established DTLS connection (using OpenSSL). Ciphersuite DTLSv1.2-ECDHE-AES256-GCM.",
            "Configured as 10.250.232.188, with SSL connected and DTLS connected",
        ] { say(line, to: runner) }
        return runner
    }

    /// The freeze from a user's log, line for line: the handshake starts and nothing more is ever
    /// printed.
    func testAFrozenHandshakeIsSilence() {
        let runner = connectedRunner()
        say("CSTP Dead Peer Detection detected dead peer!", to: runner)
        say("SSL negotiation with mfa-vpn.example.com", to: runner)

        guard case .reconnecting = runner.state else {
            return XCTFail("expected reconnecting, got \(runner.state)")
        }
        XCTAssertTrue(runner.isInHandshake)
        XCTAssertLessThan(runner.silence(), 1)
        XCTAssertEqual(runner.silence(at: SuspendingClock.now.advanced(by: .seconds(20))), 20, accuracy: 1)
    }

    /// A pause openconnect announced is not silence, or it would be taken for frozen while waiting
    /// its turn, and the session thrown away with it.
    func testAnAnnouncedPauseIsNotSilence() {
        XCTAssertEqual(Event.parse(line: "sleep 20s, remaining timeout 20s"), .pausing(seconds: 20))

        let runner = connectedRunner()
        XCTAssertFalse(runner.isInHandshake, "the first one led to a tunnel")
        say("CSTP Dead Peer Detection detected dead peer!", to: runner)
        say("sleep 20s, remaining timeout 20s", to: runner)
        say("add net 10.0.0.0: gateway 10.250.232.188", to: runner)
        XCTAssertEqual(runner.silence(at: SuspendingClock.now.advanced(by: .seconds(19))), 0)
        XCTAssertEqual(runner.silence(at: SuspendingClock.now.advanced(by: .seconds(30))), 10, accuracy: 1)
    }

    /// A reconnect nothing announced, seen only by the new handshake. Without this it ran under
    /// "Connected", and one that froze there was watched by nothing.
    func testANewHandshakeOnALiveTunnelIsAReconnect() {
        let runner = connectedRunner()
        guard case .connected = runner.state else { return XCTFail("the first handshake is not one") }
        say("SSL negotiation with mfa-vpn.example.com", to: runner)
        guard case .reconnecting = runner.state else {
            return XCTFail("expected reconnecting, got \(runner.state)")
        }
        say("CSTP connected. DPD 30, Keepalive 20", to: runner)
        guard case .connected = runner.state else {
            return XCTFail("expected connected, got \(runner.state)")
        }
    }

    /// In a user's log this reason came up ten times and not one of those reconnects recovered, so
    /// it is reported as a changed network, which starts a fresh session at once.
    func testALostAddressIsAChangedNetworkHoweverItIsReported() {
        let endings = [
            ["Failed to reconnect to host mfa-vpn.example.com: Can't assign requested address"],
            ["Write error on TLS session: 5",
             "0013D5F301000000:error:80000031:system library:tls_retry_write_records:"
                + "Can't assign requested address:../openssl/tls_common.c:1961:failure"],
        ]
        for lines in endings {
            let runner = connectedRunner()
            for line in lines { say(line, to: runner) }
            guard case .reconnecting(_, let reason) = runner.state else {
                return XCTFail("expected reconnecting, got \(runner.state)")
            }
            XCTAssertEqual(reason, OpenConnectRunner.networkChangedReason, lines[0])
        }
    }

    func testParsesFailedReconnectAttemptWithReason() {
        XCTAssertEqual(
            Event.parse(
                line: "Failed to reconnect to host mfa-vpn.example.com: Can't assign requested address"
            ),
            .reconnectAttemptFailed("Can't assign requested address")
        )
        XCTAssertEqual(
            Event.parse(line: "Failed to reconnect to host mfa-vpn.example.com: Invalid argument"),
            .reconnectAttemptFailed("Invalid argument")
        )
    }

    /// Captured on a switch to another Wi-Fi network. Before this was parsed, the app said
    /// "Connected" for the 48s until dead peer detection fired, with nothing getting through.
    func testParsesLostLocalAddress() {
        XCTAssertEqual(
            Event.parse(
                line: "807FE2FA01000000:error:80000031:system library:tls_retry_write_records:"
                    + "Can't assign requested address:../openssl-3.6.5/ssl/record/methods/"
                    + "tls_common.c:1961:tls_retry_write_records failure"
            ),
            .localAddressLost
        )
    }

    /// Both giving-up lines must be distinguished from the per-attempt failures above, or the app
    /// would keep waiting for a process that has already exited.
    func testParsesGivingUp() {
        XCTAssertEqual(Event.parse(line: "Reconnect failed"), .reconnectFailed)
        XCTAssertEqual(Event.parse(line: "CSTP reconnect failed; exiting"), .reconnectFailed)
    }

    /// The routing noise a failed teardown produces must not be mistaken for state.
    func testIgnoresRoutingTeardownNoise() {
        let noise = [
            "route: writing to routing socket: File exists",
            "add host 93.113.226.130: gateway 10.250.232.188: File exists",
            "delete net default: gateway 10.250.232.188",
            "route: writing to routing socket: Network is unreachable",
            "add net default: gateway 172.20.10.1: Network is unreachable",
            "delete net 80.75.7.41",
            "route: bad address: ",
            "route: writing to routing socket: not in table",
        ]

        for line in noise {
            XCTAssertNil(Event.parse(line: line), "should ignore: \(line)")
        }
    }

    // MARK: - Tunnel mode

    /// Route lines are how the tunnel's shape is discovered: AnyConnect calls the result
    /// "Tunnel Mode", and this is the only source openconnect gives for it.
    func testParsesRouteAdditions() {
        XCTAssertEqual(
            Event.parse(line: "add net 10.250.232.0: gateway 10.250.232.188"),
            .routeAdded(isDefault: false)
        )
        XCTAssertEqual(
            Event.parse(line: "add net default: gateway 10.250.232.188"),
            .routeAdded(isDefault: true)
        )
        XCTAssertEqual(
            Event.parse(line: "ignoring non-forwardable exclude route 0.0.0.0/32"),
            .routeExcluded
        )
    }

    /// A failed re-add during a reconnect is not a new route. Counting it would inflate the route
    /// total every time the tunnel flapped.
    func testFailedRouteAdditionIsNotCounted() {
        XCTAssertNil(
            Event.parse(line: "add host 93.113.226.130: gateway 10.250.232.188: File exists")
        )
        XCTAssertNil(
            Event.parse(line: "add net default: gateway 172.20.10.1: Network is unreachable")
        )
    }

    /// The vocabulary matches AnyConnect's, so the two can be compared side by side.
    func testTunnelModeDescribesTheSplit() {
        var tunnel = OpenConnectRunner.Tunnel()
        XCTAssertNil(tunnel.tunnelMode, "no routes yet means nothing to claim")

        tunnel.securedRouteCount = 5
        XCTAssertEqual(tunnel.tunnelMode, "Split Include")

        tunnel.carriesDefaultRoute = true
        XCTAssertEqual(tunnel.tunnelMode, "Full tunnel")

        tunnel.excludedRouteCount = 1
        XCTAssertEqual(tunnel.tunnelMode, "Split Exclude")
        XCTAssertEqual(tunnel.routeSummary, "5 secured, 1 excluded")
    }

    /// The retry window is capped well below openconnect's 300s default: after sleep every attempt
    /// fails anyway, and a fresh login is what actually recovers.
    func testCapsOpenConnectInternalRetryWindow() {
        let arguments = OpenConnectRunner.arguments(profile: .example, serverCertHash: "H")

        let index = try? XCTUnwrap(arguments.firstIndex(of: "--reconnect-timeout"))
        XCTAssertEqual(arguments[(index ?? 0) + 1], "30")
    }

    func testMissingBinaryIsReportedWithInstallAdvice() {
        XCTAssertThrowsError(
            try OpenConnectRunner.verifyBinary(at: "/nonexistent/openconnect")
        ) { error in
            let message = (error as? OpenConnectRunner.RunnerError)?.description ?? ""
            XCTAssertTrue(message.contains("brew install openconnect"), message)
        }
    }

    /// The real binary is present on this machine, which the connect path depends on.
    ///
    /// Skipped where it is not installed, such as a CI runner: the absence of openconnect there
    /// says nothing about `verifyBinary`, and `testMissingBinaryIsReportedWithInstallAdvice`
    /// already covers the path that reports it.
    func testInstalledBinaryPasses() throws {
        let path = VPNProfile.example.openconnectPath
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: path),
            "openconnect is not installed at \(path)"
        )
        XCTAssertNoThrow(try OpenConnectRunner.verifyBinary(at: path))
    }
}
