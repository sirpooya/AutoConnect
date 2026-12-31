import Foundation
import Security
import XCTest

@testable import AutoConnectCore

/// The parser exists to handle the bytes a real certificate is made of, so the fixture is one:
/// a self-signed certificate generated with openssl, whose every field is known independently.
///
/// ```
/// openssl req -x509 -newkey rsa:2048 -nodes -subj \
///   "/C=US/O=Example Services/CN=gateway.example.com" \
///   -addext "subjectAltName=DNS:gateway.example.com,DNS:*.vpn.example.com" \
///   -not_before 20260101000000Z -not_after 20360101000000Z
/// ```
///
/// It names no real gateway and its private key was thrown away.
final class PinnedCertificateTests: XCTestCase {

    // MARK: - Reading a real certificate

    func testReadsBothFingerprints() throws {
        let certificate = try fixture()
        let read = PinnedCertificate.read(certificate)

        // Cross-checked against `openssl x509 -fingerprint -sha1` and `-sha256`.
        XCTAssertEqual(read.sha1, "A8BD72900DDB4D78942A78B3A5E978C57F61F16C")
        XCTAssertEqual(
            read.sha256,
            "5C46B15ED47EBF0A7DE6F8B4AAD803F94244F55944DD"
                + "1A4F2D168809DE3740D1"
        )
    }

    func testReadsSubjectAndIssuer() throws {
        let read = PinnedCertificate.read(try fixture())

        XCTAssertEqual(read.commonName, "gateway.example.com")
        // Self-signed, so the issuer is the subject. That equality is what the editor turns into
        // "only the pin vouches for it".
        XCTAssertEqual(read.issuer, "gateway.example.com")
    }

    func testReadsSubjectAltNames() throws {
        let read = PinnedCertificate.read(try fixture())

        XCTAssertEqual(read.subjectAltNames, ["gateway.example.com", "*.vpn.example.com"])
    }

    /// Validity dates come back as `CFAbsoluteTime`, seconds from 2001 rather than 1970. Reading
    /// them as a Unix timestamp lands 31 years early and looks plausible, so the test pins the
    /// exact instants openssl was asked for.
    func testReadsValidityDates() throws {
        let read = PinnedCertificate.read(try fixture())

        XCTAssertEqual(read.notBefore, utc(year: 2026), "notBefore")
        XCTAssertEqual(read.notAfter, utc(year: 2036), "notAfter")
    }

    func testPinnedAtIsTheDateGiven() throws {
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(PinnedCertificate.read(try fixture(), pinnedAt: when).pinnedAt, when)
    }

    // MARK: - Expiry

    func testExpiryIsUnknownWithoutAValidityDate() {
        XCTAssertEqual(sample(notAfter: nil).expiry(), .unknown)
    }

    func testExpiryCountsWholeDaysRemaining() {
        let cert = sample(notAfter: day(100))
        XCTAssertEqual(cert.expiry(asOf: day(0)), .valid(daysLeft: 100))
    }

    func testExpiryWarnsInsideTheWindow() {
        let cert = sample(notAfter: day(30))

        XCTAssertEqual(cert.expiry(asOf: day(0)), .soon(daysLeft: 30))
        XCTAssertEqual(cert.expiry(asOf: day(-1)), .valid(daysLeft: 31), "one day outside")
    }

    /// Part of a day left still reads as a day left, not as none.
    func testExpiryRoundsPartialDaysUp() {
        let cert = sample(notAfter: day(0).addingTimeInterval(3600 * 11))
        XCTAssertEqual(cert.expiry(asOf: day(0)), .soon(daysLeft: 1))
    }

    func testExpiredReportsHowLongAgo() {
        let cert = sample(notAfter: day(-5))

        XCTAssertEqual(cert.expiry(asOf: day(0)), .expired(daysAgo: 5))
    }

    func testJustExpiredIsAtLeastOneDayAgo() {
        let cert = sample(notAfter: day(0).addingTimeInterval(-60))
        XCTAssertEqual(cert.expiry(asOf: day(0)), .expired(daysAgo: 1))
    }

    // MARK: - Host coverage

    func testCoversTheHostItNames() {
        let cert = sample(altNames: ["gateway.example.com"])

        XCTAssertTrue(cert.covers(host: "gateway.example.com"))
        XCTAssertTrue(cert.covers(host: "GATEWAY.example.com"), "case insensitive")
        XCTAssertTrue(cert.covers(host: "gateway.example.com:8443"), "port ignored")
        XCTAssertFalse(cert.covers(host: "vpn.example.com"))
        XCTAssertFalse(cert.covers(host: ""))
    }

    func testWildcardCoversExactlyOneLabel() {
        let cert = sample(altNames: ["*.vpn.example.com"])

        XCTAssertTrue(cert.covers(host: "eu.vpn.example.com"))
        XCTAssertFalse(cert.covers(host: "vpn.example.com"), "the bare domain is not covered")
        XCTAssertFalse(cert.covers(host: "a.b.vpn.example.com"), "one label only")
    }

    /// The common name is the fallback for certificates old enough to carry no SANs, and must
    /// not be consulted for one that does: a SAN list is the authoritative answer.
    func testCommonNameIsOnlyAFallback() {
        let withSANs = sample(commonName: "old.example.com", altNames: ["new.example.com"])
        XCTAssertFalse(withSANs.covers(host: "old.example.com"))
        XCTAssertTrue(withSANs.covers(host: "new.example.com"))

        let withoutSANs = sample(commonName: "old.example.com", altNames: [])
        XCTAssertTrue(withoutSANs.covers(host: "old.example.com"))
    }

    // MARK: - Presentation

    func testGroupedHexMatchesKeychainAccessShape() {
        XCTAssertEqual(PinnedCertificate.groupedHex("0123456789AB"), "0123 4567 89AB")
        // A trailing group shorter than the rest is kept whole, not padded.
        XCTAssertEqual(PinnedCertificate.groupedHex("0123456789"), "0123 4567 89")
        XCTAssertEqual(PinnedCertificate.groupedHex(""), "")
    }

    // MARK: - Storage

    /// Stored inside `VPNProfile`, which is decoded key by key so an older save survives. A
    /// certificate written by a newer build must round-trip through that path unchanged.
    func testSurvivesAProfileRoundTrip() throws {
        var profile = VPNProfile.example
        profile.certificateSHA1 = "A8BD72900DDB4D78942A78B3A5E978C57F61F16C"
        profile.certificate = PinnedCertificate.read(
            try fixture(),
            pinnedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let data = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(VPNProfile.self, from: data)

        XCTAssertEqual(decoded.certificate, profile.certificate)
        XCTAssertEqual(decoded.pinnedCertificate, profile.certificate)
    }

    /// A profile saved before certificates were recorded still decodes, with no details.
    func testProfileWithoutACertificateStillDecodes() throws {
        let json = """
            {"id":"\(UUID().uuidString)","host":"vpn.example.com","tunnelGroup":"G",\
            "username":"","credentialAccount":"vpn-password","passwordSource":"stored",\
            "openconnectPath":"/opt/homebrew/bin/openconnect"}
            """

        let decoded = try JSONDecoder().decode(VPNProfile.self, from: Data(json.utf8))
        XCTAssertNil(decoded.certificate)
        XCTAssertNil(decoded.pinnedCertificate)
    }

    /// Details that no longer hash to the pinned fingerprint describe a certificate this
    /// connection would refuse, so they are withheld rather than shown as current.
    func testDetailsAreWithheldWhenTheyDoNotMatchThePin() throws {
        var profile = VPNProfile.example
        profile.certificate = PinnedCertificate.read(try fixture())
        profile.certificateSHA1 = "0000000000000000000000000000000000000000"

        XCTAssertNotNil(profile.certificate)
        XCTAssertNil(profile.pinnedCertificate)
    }

    // MARK: - Helpers

    private func fixture() throws -> SecCertificate {
        let der = try XCTUnwrap(Data(base64Encoded: Self.fixtureBase64))
        return try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
    }

    private func sample(
        commonName: String? = "gateway.example.com",
        altNames: [String] = [],
        notAfter: Date? = nil
    ) -> PinnedCertificate {
        PinnedCertificate(
            sha1: "A8BD72900DDB4D78942A78B3A5E978C57F61F16C",
            sha256: "5C46B15ED47EBF0A7DE6F8B4AAD803F94244F55944DD1A4F2D168809DE3740D1",
            commonName: commonName,
            subjectAltNames: altNames,
            notAfter: notAfter
        )
    }

    /// A fixed clock, so nothing here depends on the day the suite runs.
    private func day(_ offset: Int) -> Date {
        Date(timeIntervalSince1970: 1_700_000_000)
            .addingTimeInterval(TimeInterval(offset) * 86_400)
    }

    private func utc(year: Int) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = 1
        components.day = 1
        components.timeZone = TimeZone(identifier: "UTC")
        return Calendar(identifier: .gregorian).date(from: components)!
    }

    static let fixtureBase64 = """
        MIIDojCCAoqgAwIBAgIUIb8joDzD96pvxb0ab7GsXdgzcj8wDQYJKoZIhvcNAQELBQAwRjELMAkG\
        A1UEBhMCVVMxGTAXBgNVBAoMEEV4YW1wbGUgU2VydmljZXMxHDAaBgNVBAMME2dhdGV3YXkuZXhh\
        bXBsZS5jb20wHhcNMjYwMTAxMDAwMDAwWhcNMzYwMTAxMDAwMDAwWjBGMQswCQYDVQQGEwJVUzEZ\
        MBcGA1UECgwQRXhhbXBsZSBTZXJ2aWNlczEcMBoGA1UEAwwTZ2F0ZXdheS5leGFtcGxlLmNvbTCC\
        ASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBALs3EXwnRH0VkZNakb0NjTP76j65wB7OHK65\
        PpQpiffc8KaHQjG34QfW9VyXEEqXqHrPa3dIhfbDm9PJ9+lum+Xfckfh71wuknaXmap/H8/aiUZJ\
        4AKRgKcvfgJz5jBqGIt9kisE2GXvnG/x8giFO1SAYskDYoOtGy0wx2nJTJ1E0EICUsobdVQUHJ9s\
        rBpL2Bk+6EgVGdKhP13oew3UAFTQJyfbU70aHponF5I2Ir4gfDpWYqSXktTkgYxplnqxP02y8E35\
        9DPjCWAtoO8uLiJVSudw7Z0X6eOhAx5XiN23eln198viMUfYWg7n80QC9fHpymqraQFRQwXoz2Sg\
        ETsCAwEAAaOBhzCBhDAdBgNVHQ4EFgQUN7R4IrMYl4zeUMtxSveEU9c4umgwHwYDVR0jBBgwFoAU\
        N7R4IrMYl4zeUMtxSveEU9c4umgwDwYDVR0TAQH/BAUwAwEB/zAxBgNVHREEKjAoghNnYXRld2F5\
        LmV4YW1wbGUuY29tghEqLnZwbi5leGFtcGxlLmNvbTANBgkqhkiG9w0BAQsFAAOCAQEAISqzRK+1\
        qGWFHkzK0tKrpb/kH1PNnBu+K2ex+P+JTuuXrFWMhuhZZu0LALT8iccxqV7DfJ3TbOZL+lSAAfOP\
        R+oyBGmRc8eFzll7/Dw2xbDqRB6yoT7Ac4uZHIhZrslz7u5d4K9X/FmwRtGwYd1eGcw1hd42Tg/K\
        ozBYWrpFmMs27kLSeVnCaQhGOvg4xlQjTXuiH/gZ5MMtK2Mb96wQGb7TEaaQ5z3s475LTPPsTMvy\
        baNZwnfrT9bI22nbVMgW3+owxI4bKBf3F06c01npzdH4Su9akxH3A3/mfFAA33FQXUX2vV7J5srp\
        SKgwC/IyM+LyFPG4/aFbnYTIVSCmBg==
        """
}
