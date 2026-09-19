import XCTest
@testable import AutoConnectCore

/// Fixtures are real responses captured from the gateway on 2026-08-13, with the session token
/// replaced by a placeholder. Keeping them verbatim is the point: this suite is what proves the
/// parser handles the actual bytes Cisco sends, not an idealised version of them.
final class ConfigAuthXMLTests: XCTestCase {

    // MARK: - Fixtures

    /// Response to `type="init"` with `<group-select>GROUP-B</group-select>`.
    private let samlAuthRequest = """
    <?xml version="1.0" encoding="UTF-8"?>
    <config-auth client="vpn" type="auth-request" aggregate-auth-version="2">
    <opaque is-for="sg">
    <tunnel-group>GROUP-B_Profile</tunnel-group>
    <auth-method>single-sign-on-v2</auth-method>
    <group-alias>GROUP-B</group-alias>
    <config-hash>1780275125589</config-hash>
    </opaque>
    <auth id="main">
    <title>Login</title>
    <message>Please complete the authentication process in the AnyConnect Login window.</message>
    <banner></banner>
    <sso-v2-login>https://gateway.example.com:8443/+CSCOE+/saml/sp/login?tgname=GROUP-B_Profile&#x26;acsamlcap=v2</sso-v2-login>
    <sso-v2-login-final>https://gateway.example.com:8443/+CSCOE+/saml_ac_login.html</sso-v2-login-final>
    <sso-v2-logout>https://gateway.example.com:8443/+CSCOE+/saml/sp/logout</sso-v2-logout>
    <sso-v2-logout-final>https://gateway.example.com:8443/+CSCOE+/saml_ac_login.html</sso-v2-logout-final>
    <sso-v2-token-cookie-name>acSamlv2Token</sso-v2-token-cookie-name>
    <sso-v2-error-cookie-name>acSamlv2Error</sso-v2-error-cookie-name>
    <form>
    <input type="sso" name="sso-token"></input>
    <select name="group_list" label="GROUP:">
    <option>GROUP-A</option>
    <option selected="true">GROUP-B</option>
    </select>
    </form>
    </auth>
    </config-auth>
    """

    /// Response to `type="init"` with the default group, which uses password auth rather than
    /// SAML. The parser must not mistake this for a SAML challenge.
    private let passwordAuthRequest = """
    <?xml version="1.0" encoding="UTF-8"?>
    <config-auth client="vpn" type="auth-request" aggregate-auth-version="2">
    <opaque is-for="sg">
    <tunnel-group>GROUP-A</tunnel-group>
    <group-alias>GROUP-A</group-alias>
    <config-hash>1780275125589</config-hash>
    </opaque>
    <auth id="main">
    <title>Login</title>
    <message>Please enter your username and password.</message>
    <banner></banner>
    <form>
    <input type="text" name="username" label="Username:"></input>
    <input type="password" name="password" label="Password:"></input>
    <input type="password" name="secondary_password" label="Password:"></input>
    <select name="group_list" label="GROUP:">
    <option selected="true">GROUP-A</option>
    <option>GROUP-B</option>
    </select>
    </form>
    </auth>
    </config-auth>
    """

    /// Shape of the `type="complete"` response, with a placeholder token.
    private let authComplete = """
    <?xml version="1.0" encoding="UTF-8"?>
    <config-auth client="vpn" type="complete" aggregate-auth-version="2">
    <session-token>PLACEHOLDER-SESSION-TOKEN</session-token>
    <session-id>1</session-id>
    <auth id="success">
    <message></message>
    </auth>
    <config>
    <vpn-base-config>
    <server-cert-hash>A1B2C3D4E5F60718293A4B5C6D7E8F9012345678</server-cert-hash>
    </vpn-base-config>
    </config>
    </config-auth>
    """

    // MARK: - auth-request

    func testParsesSAMLAuthRequest() throws {
        guard case .authRequest(let request) = try ConfigAuth.parse(Data(samlAuthRequest.utf8))
        else {
            return XCTFail("expected an auth-request")
        }

        XCTAssertEqual(request.authID, "main")
        XCTAssertEqual(request.title, "Login")
        XCTAssertEqual(request.error, "")
        XCTAssertEqual(request.tokenCookieName, "acSamlv2Token")
        XCTAssertEqual(request.errorCookieName, "acSamlv2Error")
        XCTAssertEqual(request.tunnelGroup, "GROUP-B_Profile")
        XCTAssertEqual(
            request.loginFinalURL.absoluteString,
            "https://gateway.example.com:8443/+CSCOE+/saml_ac_login.html"
        )
    }

    /// The login URL arrives with `&` escaped as `&#x26;`. If that is not decoded, the query
    /// loses `acsamlcap=v2` and the IdP redirect misbehaves.
    func testDecodesEscapedAmpersandInLoginURL() throws {
        guard case .authRequest(let request) = try ConfigAuth.parse(Data(samlAuthRequest.utf8))
        else {
            return XCTFail("expected an auth-request")
        }

        XCTAssertEqual(
            request.loginURL.absoluteString,
            "https://gateway.example.com:8443/+CSCOE+/saml/sp/login"
                + "?tgname=GROUP-B_Profile&acsamlcap=v2"
        )
        XCTAssertFalse(request.loginURL.absoluteString.contains("&#x26;"))
    }

    /// The opaque block is gateway state echoed back verbatim, so its contents must survive
    /// parsing intact.
    func testCapturesOpaqueBlockVerbatim() throws {
        guard case .authRequest(let request) = try ConfigAuth.parse(Data(samlAuthRequest.utf8))
        else {
            return XCTFail("expected an auth-request")
        }

        XCTAssertTrue(request.opaqueXML.hasPrefix("<opaque"))
        XCTAssertTrue(request.opaqueXML.hasSuffix("</opaque>"))
        XCTAssertTrue(request.opaqueXML.contains("<tunnel-group>GROUP-B_Profile</tunnel-group>"))
        XCTAssertTrue(request.opaqueXML.contains("<config-hash>1780275125589</config-hash>"))
        XCTAssertTrue(request.opaqueXML.contains("is-for=\"sg\""))
    }

    /// A password tunnel group has no sso-v2-login, which must be a clear error rather than a
    /// crash or a bogus URL.
    ///
    /// Reported live: a user had saved a password tunnel group, and every attempt failed here.
    /// What reached the screen was "(AutoConnectCore.ConfigAuth.ParseError error 2.)", so the
    /// message has to survive `localizedDescription` and has to name the fix, which is choosing
    /// a different group rather than retrying this one.
    func testPasswordAuthRequestIsRejectedAsNonSAML() {
        XCTAssertThrowsError(try ConfigAuth.parse(Data(passwordAuthRequest.utf8))) { error in
            XCTAssertEqual(error as? ConfigAuth.ParseError, .ssoNotOffered)

            let shown = error.localizedDescription
            XCTAssertTrue(shown.contains("does not use browser sign-in"), shown)
            XCTAssertTrue(shown.contains("Detect"), shown)
            XCTAssertFalse(shown.contains("couldn't be completed"), shown)
        }
    }

    // MARK: - Choosing a tunnel group

    /// A connection that already names a working group must cost one request and be left alone,
    /// so the group it has goes first however the gateway orders its dropdown.
    func testSavedGroupIsTriedFirst() {
        let groups = [
            ConfigAuth.TunnelGroupOption(value: "GROUP-A", label: "GROUP-A", isDefault: true),
            ConfigAuth.TunnelGroupOption(value: "GROUP-B", label: "GROUP-B"),
        ]

        XCTAssertEqual(
            ConfigAuth.groupsWorthTrying(groups, preferring: "GROUP-B"),
            ["GROUP-B", "GROUP-A"]
        )
    }

    /// With nothing saved, the gateway's own preselection is the best guess available, but it is
    /// only a starting point: every other group is still tried after it.
    func testPreselectedGroupLeadsWhenNothingIsSaved() {
        let groups = [
            ConfigAuth.TunnelGroupOption(value: "GROUP-A", label: "GROUP-A"),
            ConfigAuth.TunnelGroupOption(value: "GROUP-B", label: "GROUP-B", isDefault: true),
            ConfigAuth.TunnelGroupOption(value: "LAB", label: "LAB"),
        ]

        XCTAssertEqual(
            ConfigAuth.groupsWorthTrying(groups),
            ["GROUP-B", "GROUP-A", "LAB"]
        )
    }

    /// The reported case: nothing is marked selected, so the only ordering the gateway gives is
    /// the dropdown's, and the first entry is a password group. Every group still gets asked,
    /// which is what stops Detect settling on the first one.
    func testEveryGroupIsTriedWhenTheGatewayPrefersNone() {
        let groups = [
            ConfigAuth.TunnelGroupOption(value: "GROUP-A", label: "GROUP-A"),
            ConfigAuth.TunnelGroupOption(value: "GROUP-B", label: "GROUP-B"),
        ]

        XCTAssertEqual(ConfigAuth.groupsWorthTrying(groups), ["GROUP-A", "GROUP-B"])
    }

    /// A saved group the gateway no longer offers is not worth a request of its own.
    func testASavedGroupTheGatewayDroppedIsNotTried() {
        let groups = [ConfigAuth.TunnelGroupOption(value: "GROUP-B", label: "GROUP-B")]

        XCTAssertEqual(ConfigAuth.groupsWorthTrying(groups, preferring: "GONE"), ["GROUP-B"])
    }

    /// No group is asked twice, however many of the orderings name it.
    func testNoGroupIsAskedTwice() {
        let groups = [
            ConfigAuth.TunnelGroupOption(value: "GROUP-B", label: "GROUP-B", isDefault: true),
            ConfigAuth.TunnelGroupOption(value: "GROUP-A", label: "GROUP-A"),
        ]

        XCTAssertEqual(
            ConfigAuth.groupsWorthTrying(groups, preferring: "GROUP-B"),
            ["GROUP-B", "GROUP-A"]
        )
    }

    /// A rejection carries an error message and no login URL. Surface the gateway's reason.
    func testGatewayErrorIsSurfaced() {
        let rejected = """
        <?xml version="1.0" encoding="UTF-8"?>
        <config-auth client="vpn" type="auth-request" aggregate-auth-version="2">
        <opaque is-for="sg"><tunnel-group>GROUP-B_Profile</tunnel-group></opaque>
        <auth id="main">
        <error id="88" param1="" param2="">Login failed.</error>
        <message>Please complete the authentication process.</message>
        </auth>
        </config-auth>
        """

        XCTAssertThrowsError(try ConfigAuth.parse(Data(rejected.utf8))) { error in
            XCTAssertEqual(error as? ConfigAuth.ParseError, .gatewayError("Login failed."))
        }
    }

    // MARK: - complete

    func testParsesAuthComplete() throws {
        guard case .complete(let complete) = try ConfigAuth.parse(Data(authComplete.utf8)) else {
            return XCTFail("expected a complete response")
        }

        XCTAssertEqual(complete.authID, "success")
        XCTAssertEqual(complete.sessionToken, "PLACEHOLDER-SESSION-TOKEN")
        XCTAssertEqual(complete.serverCertHash, "A1B2C3D4E5F60718293A4B5C6D7E8F9012345678")
    }

    func testCompleteWithoutSessionTokenIsRejected() {
        let missing = """
        <?xml version="1.0" encoding="UTF-8"?>
        <config-auth client="vpn" type="complete" aggregate-auth-version="2">
        <session-token></session-token>
        <auth id="success"><message></message></auth>
        <config><vpn-base-config><server-cert-hash>ABC</server-cert-hash></vpn-base-config></config>
        </config-auth>
        """

        XCTAssertThrowsError(try ConfigAuth.parse(Data(missing.utf8))) { error in
            XCTAssertEqual(error as? ConfigAuth.ParseError, .missingElement("session-token"))
        }
    }

    func testCompleteWithoutCertHashIsRejected() {
        let missing = """
        <?xml version="1.0" encoding="UTF-8"?>
        <config-auth client="vpn" type="complete" aggregate-auth-version="2">
        <session-token>T</session-token>
        <auth id="success"><message></message></auth>
        </config-auth>
        """

        XCTAssertThrowsError(try ConfigAuth.parse(Data(missing.utf8))) { error in
            XCTAssertEqual(error as? ConfigAuth.ParseError, .missingElement("server-cert-hash"))
        }
    }

    // MARK: - Malformed input

    func testNonXMLIsRejected() {
        XCTAssertThrowsError(try ConfigAuth.parse(Data("<html>nope".utf8))) { error in
            XCTAssertEqual(error as? ConfigAuth.ParseError, .notXML)
        }
    }

    func testUnknownTypeIsRejected() {
        let unknown = """
        <?xml version="1.0" encoding="UTF-8"?>
        <config-auth client="vpn" type="something-else" aggregate-auth-version="2"/>
        """

        XCTAssertThrowsError(try ConfigAuth.parse(Data(unknown.utf8))) { error in
            XCTAssertEqual(error as? ConfigAuth.ParseError, .unexpectedType("something-else"))
        }
    }

    // MARK: - Request building

    func testInitRequestNamesTheTunnelGroupAndAdvertisesSAML() throws {
        let xml = ConfigAuth.initRequest(
            groupSelect: "GROUP-B",
            groupAccess: "https://gateway.example.com:8443"
        )

        XCTAssertTrue(xml.contains("type=\"init\""))
        XCTAssertTrue(xml.contains("<group-select>GROUP-B</group-select>"))
        XCTAssertTrue(xml.contains("<auth-method>single-sign-on-v2</auth-method>"))
        XCTAssertTrue(
            xml.contains("<group-access>https://gateway.example.com:8443</group-access>")
        )
        // Must be well formed, since the gateway is strict.
        XCTAssertNoThrow(try XMLDocument(data: Data(xml.utf8)))
    }

    func testAuthReplyEchoesOpaqueAndCarriesTheToken() throws {
        guard case .authRequest(let request) = try ConfigAuth.parse(Data(samlAuthRequest.utf8))
        else {
            return XCTFail("expected an auth-request")
        }

        let xml = ConfigAuth.authReplyRequest(
            opaqueXML: request.opaqueXML,
            ssoToken: "TOKEN-VALUE"
        )

        XCTAssertTrue(xml.contains("type=\"auth-reply\""))
        XCTAssertTrue(xml.contains("<sso-token>TOKEN-VALUE</sso-token>"))
        XCTAssertTrue(xml.contains("<tunnel-group>GROUP-B_Profile</tunnel-group>"))
        XCTAssertTrue(xml.contains("<session-token/>"))

        let document = try XMLDocument(data: Data(xml.utf8))
        let opaque = document.rootElement()?.firstChild(named: "opaque")
        XCTAssertEqual(opaque?.childText("config-hash"), "1780275125589")
    }

    /// A token containing XML-significant characters must not break the document.
    func testTokenIsEscaped() throws {
        let xml = ConfigAuth.authReplyRequest(
            opaqueXML: "<opaque is-for=\"sg\"><tunnel-group>g</tunnel-group></opaque>",
            ssoToken: "a&b<c>\"d\""
        )

        let document = try XMLDocument(data: Data(xml.utf8))
        let token = document.rootElement()?
            .firstChild(named: "auth")?
            .childText("sso-token")
        XCTAssertEqual(token, "a&b<c>\"d\"")
    }

    func testHeadersImpersonateAnyConnect() {
        let headers = ConfigAuth.headers()

        XCTAssertEqual(headers["User-Agent"], "AnyConnect Linux_64 4.7.00136")
        XCTAssertEqual(headers["X-Aggregate-Auth"], "1")
        XCTAssertEqual(headers["X-Transcend-Version"], "1")
        XCTAssertEqual(headers["Accept-Encoding"], "identity")
    }

    // MARK: - Group discovery

    /// The whole point of the probe: the group comes off the gateway, so nobody types or
    /// hardcodes it. Both captured fixtures carry the real GROUP dropdown.
    func testProbeListsTheGatewaysGroups() throws {
        let probe = try ConfigAuth.parseProbe(Data(passwordAuthRequest.utf8))

        XCTAssertEqual(probe.groups.map(\.value), ["GROUP-A", "GROUP-B"])
        XCTAssertEqual(probe.defaultGroup, "GROUP-A")
    }

    func testProbeHonoursTheGatewaysPreselection() throws {
        let probe = try ConfigAuth.parseProbe(Data(samlAuthRequest.utf8))

        // The alias is what goes back as group-select, not the tunnel-group in <opaque>.
        XCTAssertEqual(probe.defaultGroup, "GROUP-B")
        XCTAssertEqual(probe.groups.count, 2)
    }

    /// A gateway with one group answers with its challenge and no dropdown. The group it names
    /// in the opaque block is then the only choice there is.
    func testProbeFallsBackToTheOpaqueTunnelGroup() throws {
        let noDropdown = """
        <?xml version="1.0" encoding="UTF-8"?>
        <config-auth client="vpn" type="auth-request" aggregate-auth-version="2">
        <opaque is-for="sg">
        <tunnel-group>ONLY-VPN</tunnel-group>
        </opaque>
        <auth id="main">
        <title>Login</title>
        </auth>
        </config-auth>
        """

        let probe = try ConfigAuth.parseProbe(Data(noDropdown.utf8))

        XCTAssertEqual(probe.groups, [
            ConfigAuth.TunnelGroupOption(value: "ONLY-VPN", label: "ONLY-VPN", isDefault: true)
        ])
    }

    func testProbeSurfacesAGatewayError() {
        let rejected = """
        <?xml version="1.0" encoding="UTF-8"?>
        <config-auth client="vpn" type="auth-request" aggregate-auth-version="2">
        <auth id="main">
        <error id="1" param1="" param2="">Login denied, unauthorized.</error>
        </auth>
        </config-auth>
        """

        XCTAssertThrowsError(try ConfigAuth.parseProbe(Data(rejected.utf8))) { error in
            XCTAssertEqual(
                error as? ConfigAuth.ParseError,
                .gatewayError("Login denied, unauthorized.")
            )
        }
    }

    func testInitRequestWithoutAGroupOmitsGroupSelect() {
        let xml = ConfigAuth.initRequest(
            groupSelect: nil,
            groupAccess: "https://vpn.example.com:443"
        )

        XCTAssertFalse(xml.contains("<group-select>"))
        XCTAssertTrue(xml.contains("<group-access>https://vpn.example.com:443</group-access>"))
        // An empty string means the same thing as nil: ask, do not assert.
        XCTAssertFalse(
            ConfigAuth.initRequest(groupSelect: "", groupAccess: "x").contains("<group-select>")
        )
    }

    // MARK: - Profile

    func testProfileDerivesGatewayURLs() {
        let profile = VPNProfile.example

        XCTAssertEqual(profile.gatewayURL?.absoluteString, "https://vpn.example.com:443/")
        XCTAssertEqual(profile.groupAccess, "https://vpn.example.com:443")
        XCTAssertEqual(profile.tunnelGroup, "EXAMPLE-VPN")
    }

    func testEmptyProfileIsIncompleteUntilAGatewayIsConfigured() {
        XCTAssertFalse(VPNProfile.empty.isComplete)
        XCTAssertTrue(VPNProfile.example.isComplete)

        // A gateway with no group or no pin is not ready to connect either.
        var missingGroup = VPNProfile.example
        missingGroup.tunnelGroup = ""
        XCTAssertFalse(missingGroup.isComplete)

        var missingPin = VPNProfile.example
        missingPin.certificateSHA1 = nil
        XCTAssertFalse(missingPin.isComplete)
    }

    func testProfileNormalizesFingerprint() {
        var profile = VPNProfile.example
        profile.certificateSHA1 = "a1:b2:c3:d4:e5:f6:07:18:29:3a:4b:5c:6d:7e:8f:90:12:34:56:78"

        XCTAssertEqual(
            profile.normalizedCertificateSHA1,
            "A1B2C3D4E5F60718293A4B5C6D7E8F9012345678"
        )
    }
}
