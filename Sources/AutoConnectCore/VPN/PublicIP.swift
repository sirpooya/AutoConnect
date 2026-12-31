import Foundation

/// The address the internet sees this Mac at, and the country it appears to be in.
///
/// Shown as a flag beside the connection name, so a glance says where traffic is leaving from:
/// the VPN's country while connected, the network's own when not. Pure and here rather than in
/// the app so the parsing of each service's answer is tested against what it actually sends.
public struct PublicIP: Equatable, Sendable {

    public var address: String

    /// ISO 3166-1 alpha-2, upper case.
    public var countryCode: String

    public init(address: String, countryCode: String) {
        self.address = address
        self.countryCode = countryCode.uppercased()
    }

    /// The country's flag, built from its two regional indicator letters.
    public var flag: String? { Self.flag(countryCode: countryCode) }

    public static func flag(countryCode: String) -> String? {
        let letters = countryCode.uppercased().unicodeScalars
        guard letters.count == 2,
              letters.allSatisfy({ $0.value >= 65 && $0.value <= 90 })
        else { return nil }
        let base: UInt32 = 0x1F1E6 - 65
        var flag = ""
        for letter in letters {
            guard let scalar = Unicode.Scalar(base + letter.value) else { return nil }
            flag.unicodeScalars.append(scalar)
        }
        return flag
    }

    /// The services asked, in order. One HTTPS request each returns both the address and the
    /// country, with no key. ipinfo.io first; ipwho.is when it is filtered, rate limited or down.
    public enum Source: CaseIterable, Sendable {
        case ipinfo
        case ipwhois

        public var url: URL {
            switch self {
            case .ipinfo: URL(string: "https://ipinfo.io/json")!
            case .ipwhois: URL(string: "https://ipwho.is/")!
            }
        }

        /// Reads the service's JSON answer. Nil for anything that is not a usable answer: an
        /// error body, a rate limit message, a missing country.
        public func parse(_ data: Data) -> PublicIP? {
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let address = json["ip"] as? String, !address.isEmpty
            else { return nil }

            let country: String?
            switch self {
            case .ipinfo:
                country = json["country"] as? String
            case .ipwhois:
                guard json["success"] as? Bool != false else { return nil }
                country = json["country_code"] as? String
            }
            guard let country, PublicIP.flag(countryCode: country) != nil else { return nil }
            return PublicIP(address: address, countryCode: country)
        }
    }
}
