import AppKit
import AutoConnectCore
import CryptoKit
import Foundation
import ServiceManagement

/// Whether the VPN can start: the engine is installed where only root can write and the sudo rule
/// covers it. Set up with one macOS password prompt (`requestApproval`), never a Terminal command.
///
/// Decided from what is on disk and what sudo answers, never from a "first run" flag (the rule
/// osx-flipoff learned the hard way). An update that ships the same openconnect needs nothing;
/// one that ships a new openconnect asks once more, because the installed copy no longer matches.
@MainActor
final class PrivilegedAccessModel: ObservableObject {
    static let shared = PrivilegedAccessModel()

    enum Status: Equatable {
        /// Not answered yet. Treated as allowed for display: assuming the opposite flashed the
        /// Allow prompt for a moment on every launch of an app that was already set up.
        case checking
        case ready
        case needsApproval
        /// Running outside a bundle (`swift run`), where there is no engine to install.
        case unavailable
    }

    @Published private(set) var status: Status = .checking
    @Published private(set) var errorMessage: String?
    @Published private(set) var isInstalling = false

    var needsApproval: Bool { status == .needsApproval }

    private var activationObserver: NSObjectProtocol?

    private init() {
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        Self.removeEarlierHelper()
        refresh()
    }

    func refresh() {
        Task {
            let current = await Task.detached(priority: .userInitiated) { Self.check() }.value
            if current != status { status = current }
            if current == .ready { errorMessage = nil }
        }
    }

    /// One password prompt, then the VPN and the internet block both work without asking again.
    func requestApproval() {
        guard !isInstalling else { return }
        errorMessage = nil
        isInstalling = true
        Task {
            let failure = await Task.detached(priority: .userInitiated) { Self.install() }.value
            isInstalling = false
            if let failure {
                errorMessage = failure
                DiagnosticLog.write("setup: \(failure)")
            } else {
                DiagnosticLog.write("setup: engine and sudo rule installed")
            }
            refresh()
        }
    }

    // MARK: - Off the main thread

    /// The bundled engine: what gets installed, and what the installed copy is compared against.
    nonisolated static var bundledEngine: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/AutoConnectOpenConnect")
    }

    nonisolated static var bundledScript: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/vpnc-script")
    }

    nonisolated static func check() -> Status {
        guard FileManager.default.fileExists(atPath: bundledEngine.path) else { return .unavailable }
        guard FileManager.default.isExecutableFile(atPath: PrivilegedInstall.openconnectPath),
              digest(of: URL(fileURLWithPath: PrivilegedInstall.openconnectPath)) == digest(of: bundledEngine)
        else { return .needsApproval }

        // `sudo -l` with a command answers whether the rule covers it, without running it.
        let covered = [
            [PrivilegedInstall.openconnectPath],
            [KillSwitch.pfctl] + KillSwitch.flushArguments,
        ].allSatisfy { BoundedProcess.run("/usr/bin/sudo", ["-n", "-l"] + $0)?.status == 0 }
        return covered ? .ready : .needsApproval
    }

    /// Stages the three files as the user, then runs the one root command behind macOS's own
    /// password prompt. Returns a message only for a real failure: cancelling the prompt is the
    /// user's answer, not an error.
    nonisolated static func install() -> String? {
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("autoconnect-setup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }

        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try FileManager.default.copyItem(
                at: bundledEngine, to: staging.appendingPathComponent("openconnect")
            )
            let script = try String(contentsOf: bundledScript, encoding: .utf8)
            try PrivilegedInstall.withoutPersistentDNS(script)
                .write(to: staging.appendingPathComponent("vpnc-script"), atomically: true, encoding: .utf8)
            let rule = SetupCommands.sudoersRule(
                user: NSUserName(), binaryPath: PrivilegedInstall.openconnectPath
            )
            try (rule + "\n")
                .write(to: staging.appendingPathComponent("sudoers"), atomically: true, encoding: .utf8)
        } catch {
            return "Could not prepare the setup: \(error.localizedDescription)"
        }

        var errorInfo: NSDictionary?
        let source = PrivilegedInstall.appleScript(staging: staging.path)
        let result = DispatchQueue.main.sync {
            NSAppleScript(source: source)?.executeAndReturnError(&errorInfo)
        }
        if result == nil {
            let code = errorInfo?[NSAppleScript.errorNumber] as? Int
            if code == -128 { return nil }  // The user cancelled the password prompt.
            let message = errorInfo?[NSAppleScript.errorMessage] as? String ?? "unknown error"
            return "macOS didn’t complete the setup: \(message)"
        }
        return nil
    }

    nonisolated private static func digest(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// An earlier build registered a background helper. It no longer exists, so its Login Items
    /// entry is taken away rather than left behind pointing at nothing.
    private static func removeEarlierHelper() {
        let service = SMAppService.daemon(plistName: "com.pooya.AutoConnect.VPNHelper.plist")
        guard service.status == .enabled || service.status == .requiresApproval else { return }
        service.unregister { error in
            DiagnosticLog.write(error.map { "setup: could not remove the old helper: \($0)" }
                ?? "setup: removed the old background helper")
        }
    }
}

/// openconnect, run as root through the sudo rule, its output fed to an `OpenConnectRunner`.
final class SudoTunnel: @unchecked Sendable {
    private var process: Process?
    private let runner: OpenConnectRunner

    init(runner: OpenConnectRunner) {
        self.runner = runner
    }

    /// Starts openconnect and hands it the session cookie on stdin. Returns a message on failure.
    func start(gateway: String, serverCertHash: String, sessionToken: String) -> String? {
        let profile = VPNProfile(
            host: gateway,
            tunnelGroup: "",
            openconnectPath: PrivilegedInstall.openconnectPath,
            vpncScriptPath: PrivilegedInstall.scriptPath
        )
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-n"] + OpenConnectRunner.arguments(
            profile: profile, serverCertHash: serverCertHash
        )

        let output = Pipe()
        let input = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = input

        // availableData returns whatever has arrived. Waiting for a fixed count is what once held
        // the "Connected" line back until openconnect exited.
        output.fileHandleForReading.readabilityHandler = { [runner] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            DispatchQueue.main.async { runner.receive(data) }
        }
        process.terminationHandler = { [runner] finished in
            output.fileHandleForReading.readabilityHandler = nil
            let status = finished.terminationStatus
            DispatchQueue.main.async { runner.exited(status: status) }
        }

        do {
            try process.run()
        } catch {
            return "Could not start the VPN engine: \(error.localizedDescription)"
        }
        self.process = process
        try? input.fileHandleForWriting.write(contentsOf: Data((sessionToken + "\n").utf8))
        try? input.fileHandleForWriting.close()
        return nil
    }

    /// Stops it. The signal comes through sudo too, matched on the pid-file marker only this
    /// app's openconnect carries, so an openconnect the user started themselves is left alone.
    func stop() {
        guard let process, process.isRunning else { return }
        BoundedProcess.run("/usr/bin/sudo", ["-n"] + OpenConnectRunner.shutdownArguments())
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline { usleep(50_000) }
    }

    var isRunning: Bool { process?.isRunning == true }
}
