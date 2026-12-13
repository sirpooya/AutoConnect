import Foundation

/// The two things a user has to do by hand before a tunnel can come up, expressed as commands
/// they can copy rather than as prose pointing somewhere else.
///
/// "See the README" is a dead end for anyone who downloaded the app: there is no README beside
/// it. So both setup steps live here as an exact line, and both are built from the same constants
/// `OpenConnectRunner` launches with, so a sudo rule the user pastes cannot drift from the process
/// it has to cover.
public enum SetupCommands {

    // MARK: - Installing openconnect

    /// Where Homebrew puts its own binary, Apple Silicon first, then Intel.
    public static let homebrewCandidates = [
        "/opt/homebrew/bin/brew",
        "/usr/local/bin/brew",
    ]

    /// Whether Homebrew is on this machine at all, which decides which advice is true.
    public static func homebrewPath(
        exists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        homebrewCandidates.first(where: exists)
    }

    /// What to say when openconnect is missing, and the one thing to do about it.
    public struct InstallAdvice: Equatable {
        /// One or two sentences, shown under the card.
        public let message: String
        /// The line to copy, or nil when the next step is not a command.
        public let command: String?
        /// Where to send someone who has no command to run.
        public let link: URL?
    }

    /// Two cases, because their first step differs. With Homebrew present there is a command that
    /// works; without it the same command fails with "brew: command not found", which reads as the
    /// app being wrong rather than as a missing package manager.
    public static func openconnectInstall(homebrewInstalled: Bool) -> InstallAdvice {
        if homebrewInstalled {
            return InstallAdvice(
                message: """
                    openconnect is not installed. Copy the command, run it in Terminal, and this \
                    row goes away. If you already have openconnect elsewhere, use Locate instead.
                    """,
                command: "brew install openconnect",
                link: nil
            )
        }

        return InstallAdvice(
            message: """
                openconnect is not installed, and neither is Homebrew, which is where it comes \
                from. Install Homebrew first, then run: brew install openconnect.
                """,
            command: nil,
            link: URL(string: "https://brew.sh")
        )
    }

    // MARK: - The sudo rule

    /// A drop-in rather than an edit of `/etc/sudoers`: one file this app owns can be reviewed and
    /// deleted on its own.
    public static let sudoersFile = "/etc/sudoers.d/autoconnect"

    /// Written here first so a malformed rule can be checked before it counts. sudo ignores any
    /// filename in `sudoers.d` containing a dot, which is what makes this staging path inert.
    static let sudoersStagingFile = sudoersFile + ".tmp"

    /// The rule itself: root for the tunnel binary, the one signal that stops it, and the four
    /// `pfctl` commands the kill switch runs.
    ///
    /// Every command comes from `OpenConnectRunner` or `KillSwitch`, so a rule copied out of
    /// Settings covers exactly what the app runs, including the pid-file marker that keeps
    /// shutdown off any openconnect the user started themselves.
    public static func sudoersRule(user: String, binaryPath: String) -> String {
        let shutdown = OpenConnectRunner.shutdownArguments().joined(separator: " ")
        // Clearing a stale host route left by a crashed tunnel, which is otherwise a timeout
        // with no explanation. Host routes only.
        let staleRoute = (RoutePreflight.deleteCommand(for: "*")).joined(separator: " ")
        let commands = [sanitized(binaryPath), shutdown, staleRoute] + KillSwitch.sudoersCommands
        return "\(sanitized(user)) ALL=(root) NOPASSWD: \(commands.joined(separator: ", "))"
    }

    /// One line to paste in Terminal.
    ///
    /// It stages, validates with `visudo -c`, then moves into place. A broken file in `sudoers.d`
    /// breaks sudo for everything on the machine, not just this app, so the check is not optional.
    public static func sudoersInstallCommand(user: String, binaryPath: String) -> String {
        let rule = sudoersRule(user: user, binaryPath: binaryPath)
        return "sudo sh -c 'echo \"\(rule)\" > \(sudoersStagingFile)"
            + " && visudo -cf \(sudoersStagingFile)"
            + " && chmod 440 \(sudoersStagingFile)"
            + " && mv \(sudoersStagingFile) \(sudoersFile)'"
    }

    /// Removing it again, which belongs next to installing it.
    public static var sudoersRemoveCommand: String {
        "sudo rm \(sudoersFile)"
    }

    /// Quotes and newlines cannot survive into a shell line the user is told to trust.
    ///
    /// A user name comes from the system and a path from a file picker, so neither is expected to
    /// contain any of these. Stripping them anyway keeps the worst case a command that fails
    /// rather than a command that runs something else.
    private static func sanitized(_ value: String) -> String {
        value.filter { !"'\"\\\n\r`$".contains($0) }
    }
}

/// The one-click setup: a single macOS password prompt that puts the VPN engine somewhere only
/// root can write and installs the sudo rule that lets the app run it.
///
/// This replaced a privileged helper registered with SMAppService. That needs the app signed by
/// an Apple team, and release builds are ad-hoc signed on CI, so a released copy could never have
/// started the VPN. A sudo rule needs no signature at all, and the password prompt means nobody
/// pastes anything into Terminal.
public enum PrivilegedInstall {
    /// Root-owned, so nothing running as the user can swap the binary the rule trusts. The rule
    /// must never point into the app bundle, which the user can overwrite.
    public static let directory = "/Library/PrivilegedHelperTools/AutoConnect"
    public static var openconnectPath: String { directory + "/openconnect" }
    public static var scriptPath: String { directory + "/vpnc-script" }

    /// Whether the installed engine is the one this build ships, judged by the version each
    /// reports rather than by their bytes.
    ///
    /// Bytes changed on every update even when OpenConnect did not: the engine is rebuilt and
    /// re-signed with each release, and a local build signs it with a different identity again,
    /// so a SHA-256 match asked for the password after every update. The installed copy is
    /// root-owned, so nothing but the setup prompt can have put a different program there; what
    /// is worth asking about is a new OpenConnect, and the version is exactly that.
    public static func isCurrent(installedVersion: String?, bundledVersion: String?) -> Bool {
        guard let installedVersion, let bundledVersion else { return false }
        return installedVersion == bundledVersion
    }

    /// What the earlier helper build left behind, removed by the same prompt.
    static let leftoverHelperDirectory = "/private/var/db/com.pooya.AutoConnect"

    /// The shell command the password prompt runs as root.
    ///
    /// `staging` holds three files the app prepared as the user: `openconnect`, `vpnc-script` and
    /// `sudoers`. Everything is installed root-owned, and the rule is checked with `visudo` before
    /// it counts, because a broken file in sudoers.d breaks sudo for the whole machine.
    public static func rootCommand(staging: String) -> String {
        let stage = quoted(staging)
        let staged = SetupCommands.sudoersStagingFile
        return [
            "/usr/bin/install -d -o root -g wheel -m 755 \(quoted(directory))",
            "/usr/bin/install -o root -g wheel -m 755 \(stage)/openconnect \(quoted(openconnectPath))",
            "/usr/bin/install -o root -g wheel -m 755 \(stage)/vpnc-script \(quoted(scriptPath))",
            "/usr/bin/install -o root -g wheel -m 440 \(stage)/sudoers \(staged)",
            "/usr/sbin/visudo -cf \(staged)",
            "/bin/mv -f \(staged) \(SetupCommands.sudoersFile)",
            "/bin/rm -rf \(quoted(leftoverHelperDirectory))",
        ].joined(separator: " && ")
    }

    /// The same command, as the AppleScript that asks macOS for the password to run it.
    public static func appleScript(staging: String) -> String {
        let command = rootCommand(staging: staging)
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "do shell script \"\(command)\" with administrator privileges"
    }

    /// Single-quoted for the shell. Paths here come from the app and the temporary directory,
    /// never from user input, but a quote inside one still cannot break out.
    static func quoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Drops vpnc-script's "for newer macOS" `networksetup -setdnsservers` step, connect and
    /// disconnect alike.
    ///
    /// The tunnel's DNS is already published the proper way, through `scutil` into
    /// State:/Network/Service/<utun>/DNS, which is what `scutil --dns` shows working. The extra step
    /// looks up the network service behind the default route, but by then the default route is the
    /// tunnel, which has no service, so it failed every time with " is not a recognized network
    /// service." Had it found one it would have been worse: it writes the VPN's DNS permanently into
    /// the user's Wi-Fi settings, and on disconnect sets them to Empty, erasing any DNS servers the
    /// user had chosen. Each line becomes a no-op rather than being deleted, so the case branch it
    /// sits in can never end up empty.
    public static func withoutPersistentDNS(_ script: String) -> String {
        script
            .components(separatedBy: "\n")
            .map { line in
                let code = line.trimmingCharacters(in: .whitespaces)
                let isDNSStep = code.hasPrefix("ACTIVE_INTERFACE=")
                    || code.hasPrefix("ACTIVE_NETWORK_SERVICE=")
                    || code.hasPrefix("networksetup -setdnsservers")
                guard isDNSStep else { return line }
                let indent = line.prefix { $0 == "\t" || $0 == " " }
                return indent + ": # persistent networksetup DNS step removed by AutoConnect"
            }
            .joined(separator: "\n")
    }
}
