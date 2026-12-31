import XCTest

@testable import AutoConnectCore

final class PublicIPTests: XCTestCase {

    func testFlagFromCountryCode() {
        XCTAssertEqual(PublicIP.flag(countryCode: "DE"), "🇩🇪")
        XCTAssertEqual(PublicIP.flag(countryCode: "ir"), "🇮🇷")
    }

    func testNoFlagForSomethingThatIsNotACountryCode() {
        XCTAssertNil(PublicIP.flag(countryCode: ""))
        XCTAssertNil(PublicIP.flag(countryCode: "DEU"))
        XCTAssertNil(PublicIP.flag(countryCode: "1A"))
    }

    /// The shape ipinfo.io's `/json` answers with, trimmed.
    func testParsesIPInfo() {
        let body = Data("""
        {"ip":"203.0.113.7","city":"Frankfurt am Main","region":"Hesse","country":"DE",
         "org":"AS3320 Deutsche Telekom AG","timezone":"Europe/Berlin"}
        """.utf8)
        XCTAssertEqual(
            PublicIP.Source.ipinfo.parse(body),
            PublicIP(address: "203.0.113.7", countryCode: "DE")
        )
    }

    /// Without a token, ipinfo.io answers a rate limit with an error object, not an address.
    func testIPInfoRateLimitIsNoAnswer() {
        let body = Data(#"{"status":429,"error":{"title":"Rate limit exceeded"}}"#.utf8)
        XCTAssertNil(PublicIP.Source.ipinfo.parse(body))
    }

    /// The shape ipwho.is answers with, trimmed.
    func testParsesIPWhois() {
        let body = Data("""
        {"ip":"203.0.113.7","success":true,"type":"IPv4","country":"Germany","country_code":"DE"}
        """.utf8)
        XCTAssertEqual(
            PublicIP.Source.ipwhois.parse(body),
            PublicIP(address: "203.0.113.7", countryCode: "DE")
        )
    }

    func testIPWhoisFailureIsNoAnswer() {
        let body = Data(#"{"ip":"203.0.113.7","success":false,"message":"Reserved range"}"#.utf8)
        XCTAssertNil(PublicIP.Source.ipwhois.parse(body))
    }

    func testGarbageIsNoAnswer() {
        XCTAssertNil(PublicIP.Source.ipinfo.parse(Data("<html>blocked</html>".utf8)))
    }
}
