import Foundation

/// Remembers whether the VPN switch was on, so the next launch can put it back.
///
/// A crash, a restart or an update ends the app without the user having asked for the VPN to be
/// off. What is saved is what the switch showed, never what the app was asked to do: an attempt
/// that failed for good shows the switch off, and dialling it again at every login would only
/// repeat the failure, with a refused password spending the account's lockout budget each time.
public enum SwitchMemory {

    private static let defaultsKey = "autoconnect.switchedOn"

    public static func record(isOn: Bool, defaults: UserDefaults = .standard) {
        // Asked on every phase change, including each statistics sample of a connected tunnel.
        guard wasOn(defaults: defaults) != isOn else { return }
        defaults.set(isOn, forKey: defaultsKey)
    }

    public static func wasOn(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: defaultsKey)
    }

    /// Whether a launch should switch the VPN back on.
    ///
    /// - Parameters:
    ///   - isIdle: nothing is up or being built. A tunnel that outlived the app has been adopted
    ///     by now, and one the user has just switched on is already under way.
    ///   - isConfigured: there is a complete connection to dial.
    ///   - needsApproval: the one-time password setup is missing, so the panel is asking for that.
    public static func shouldResume(
        wasOn: Bool, isIdle: Bool, isConfigured: Bool, needsApproval: Bool
    ) -> Bool {
        wasOn && isIdle && isConfigured && !needsApproval
    }
}
