import AppKit
import QuartzCore
import AutoConnectCore
import Combine
import SwiftUI

/// Owns the menu bar item and the panel it opens.
///
/// This is AppKit rather than SwiftUI's `MenuBarExtra` because `MenuBarExtra` gives no control
/// over where its window lands: it hugs whichever screen edge it happens to be near. An
/// `NSPopover` anchored to the status item button is always centred on the icon instead.
@MainActor
final class StatusItemController: NSObject, NSApplicationDelegate {
    /// Declared first on purpose. Stored properties initialise in declaration order, and the
    /// stores below read the Keychain services and defaults keys that the rename moved, so this
    /// has to have moved them by the time `state` asks for the accounts.
    private let carriedOldData = LegacyMigration.runIfNeeded()

    // Reachable from the App scene, which hands them to the Settings pane.
    let state = AppState()
    let vpn = VPNController()
    /// Turns phase changes into banners, when Settings says to. Silent by default.
    let notifier = VPNStatusNotifier()
    /// Where traffic leaves from, shown as a flag beside the connection name.
    let publicIP = PublicIPMonitor()
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()

    /// True while a system window (file picker, capture overlay) is part of an add in progress.
    /// The panel must survive losing focus to those, but only to those.
    private var isPinned = false
    /// When a press on the menu bar icon last made AppKit close the panel. See `toggle`.
    private var iconPressClosedPanelAt: TimeInterval?
    private var terminationSignalSource: DispatchSourceSignal?

    private var cancellables = Set<AnyCancellable>()

    /// Catches a termination signal so the tunnel still comes down.
    ///
    /// `applicationWillTerminate` covers Cmd+Q and the Quit button, but a SIGTERM (a `pkill`, or a
    /// tool stopping the app) can end the process without AppKit running that. A signal source
    /// keeps the promise that quitting means disconnected.
    ///
    /// SIGKILL cannot be caught by anything; adoption is what covers that case.
    private func installTerminationSignalHandler() {
        // The default disposition has to be ignored, or the process dies before the handler runs.
        signal(SIGTERM, SIG_IGN)

        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.applicationWillTerminate(
                    Notification(name: NSApplication.willTerminateNotification)
                )
                NSApp.terminate(nil)
            }
        }
        source.resume()
        terminationSignalSource = source
    }

    /// Takes the tunnel down with the app.
    ///
    /// openconnect is a separate root process, so without this it keeps running after a quit and
    /// the machine stays on the VPN with nothing managing it. Adoption exists for the cases this
    /// cannot cover, a crash or a force quit. The switch's position is kept, so the next launch
    /// brings the VPN back if it was on.
    func applicationWillTerminate(_ notification: Notification) {
        vpn.prepareToQuit()

        // Before the guard: a block is up exactly when the tunnel is not, and nothing will be
        // left running to lift it.
        vpn.releaseKillSwitchNow()

        guard vpn.isConnected || vpn.hasRunningTunnel else { return }

        DiagnosticLog.write("quit: tearing down the tunnel")
        vpn.disconnect()
    }

    /// Keeps the app alive when its last window closes.
    ///
    /// A menu bar app's windows are incidental: closing Settings or the playground must leave the
    /// status item running. SwiftUI's app lifecycle otherwise terminates on the last window, which
    /// makes closing Settings look exactly like a crash.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Refuses AppKit's offer to open an "untitled" window at launch.
    ///
    /// Launching an app with no document and no visible window makes AppKit ask for one, and with
    /// a SwiftUI `Settings` scene as the only candidate that is what it opens. This app's entire
    /// interface is the menu bar item, so the answer is always no.
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        false
    }

    /// Refuses AppKit's offer to open a window when the app is activated with none visible.
    ///
    /// Without this, clicking the menu bar icon can surface the Settings scene: AppKit treats an
    /// activation with no visible windows as a reopen and picks a scene itself. Settings must only
    /// appear when it is asked for.
    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows: Bool
    ) -> Bool {
        false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Opt out of window restoration. With the system's "Close windows when quitting an app"
        // unchecked, macOS reopens whatever was on screen at quit, so a Settings window left open
        // comes back by itself on the next launch and reads as the app opening it unbidden.
        //
        // Do NOT try to fix this by closing windows in this method: closing SwiftUI's own scene
        // windows during launch makes the app terminate immediately with exit 0.
        UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": false])

        // Keeps the activation policy honest even for windows opened outside `claim`, such as
        // Settings via Cmd+comma.
        installTerminationSignalHandler()
        WindowActivation.startObserving()
        WindowActivation.evaluate()

        // In-app updates. Started here rather than lazily from About, so a build left running for
        // weeks still learns that a new one exists. The closure is the tunnel gate: a scheduled
        // check that offered an update mid-session would be offering to drop the connection.
        UpdateController.shared.start { [weak self] in
            guard let self else { return false }
            return vpn.isConnected || vpn.hasRunningTunnel || vpn.phase.isWorking
        }

        // Starts the setup check now, so it has answered long before the panel is first opened.
        _ = PrivilegedAccessModel.shared

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.imagePosition = .imageOnly
        item.button?.target = self
        item.button?.action = #selector(toggle)
        // On press, as the system's own menu bar items open, so the press that closes the panel
        // and the toggle it sends arrive milliseconds apart however long the button is held.
        item.button?.sendAction(on: [.leftMouseDown])
        statusItem = item

        // The icon is the only thing visible when the panel is closed, so it carries the one
        // fact worth knowing at a glance: whether the tunnel is up.
        apply(phase: vpn.phase)
        notifier.isPanelShown = { [weak self] in self?.popover.isShown ?? false }
        vpn.onCertificateRenewed = { [weak self] certificate in
            guard let self else { return }
            notifier.certificateRenewed(gateway: vpn.profile.displayName, certificate: certificate)
        }
        vpn.$phase
            .sink { [weak self] phase in
                guard let self else { return }
                apply(phase: phase)
                publicIP.phaseChanged(phase)
                // The icon is for whoever is looking at the menu bar; the banner is for whoever
                // is not. Both are driven from the one place the phase is observed.
                notifier.record(
                    phase: phase,
                    gateway: vpn.profile.displayName,
                    isRenewing: vpn.isRenewing
                )
            }
            .store(in: &cancellables)

        let hosting = NSHostingController(
            rootView: MenuPanel()
                .environmentObject(state)
                .environmentObject(vpn)
                .environmentObject(notifier)
                .environmentObject(publicIP)
        )
        publicIP.start()
        // Let SwiftUI drive the popover's height, so the panel grows and shrinks with the
        // account list instead of being pinned to a guessed size.
        hosting.sizingOptions = [.preferredContentSize]

        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.animates = false
        // The panel's clocks and animations run only while it is open. See `isPanelVisible`.
        popover.delegate = self
        state.setPanelVisible(false)

        PanelPin.onChange = { [weak self] pinned in
            guard let self else { return }
            // A transient popover closes as soon as another window takes focus, which the file
            // picker and the capture overlay both do. Switching behaviour keeps it up for the
            // duration, then hands dismissal back to the system.
            isPinned = pinned
            popover.behavior = pinned ? .applicationDefined : .transient
            if !pinned { reopen() }
        }

        #if DEBUG
        // The only way in, now that the footer button is gone:
        //   build/AutoConnect.app/Contents/MacOS/AutoConnect --playground
        if CommandLine.arguments.contains("--playground") {
            PlaygroundWindow.shared.show()
        }

        // Same reasoning as the playground flag, and it has to exist for the same reason: a
        // popover in an accessory app is invisible to accessibility, so the camera path cannot be
        // reached by UI scripting and cannot be exercised without a human clicking the menu.
        //   build/AutoConnect.app/Contents/MacOS/AutoConnect --camera-scan
        if CommandLine.arguments.contains("--camera-scan") {
            state.scanCamera()
        }
        #endif

        // Switching to another app should put the panel away. A popover left open while the app
        // is in the background is the one thing a menu bar panel must never do.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidResignActive),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )

        // Choosing a different glyph set in the playground should show up in the real menu bar
        // immediately. AppKit observes nothing by itself, hence the notification.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paramsChanged),
            name: .vpnStatusParamsChanged,
            object: nil
        )

        // The Settings switch for the coloured dot writes straight to defaults.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(paramsChanged),
            name: UserDefaults.didChangeNotification,
            object: nil
        )

        // Last, so the icon and the banners are already watching when the phase moves.
        vpn.resumeIfLeftOn()
    }

    /// Only a live tunnel counts as connected: connecting and failed both show the off glyph, so
    /// the icon never claims protection the machine does not have. With the coloured style on,
    /// work under way also earns an orange dot on that off glyph.
    private func apply(phase: VPNController.Phase) {
        let status: MenuBarIcon.Status
        if case .connected = phase {
            status = .connected
        } else {
            status = phase.isWorking ? .working : .off
        }

        let set = MenuBarIconSet(rawValue: VPNStatusParams.shared.menuBarIconSet) ?? .keyholeArc
        statusItem?.button?.image = MenuBarIcon.image(
            status: status, set: set, coloured: MenuBarIcon.colouredDot
        )
        statusItem?.button?.toolTip = "AutoConnect: \(phase.label)"
        setBreathing(status == .working)
    }

    /// While work is under way the whole icon fades between dim and full, the way macOS's own
    /// Personal Hotspot icon does while it joins: about 2s a breath, measured from a recording.
    /// A Core Animation loop on the button's layer, so it costs no redraws, and nothing under
    /// Reduce Motion, where the orange dot or the outline already says it is not connected.
    private func setBreathing(_ on: Bool) {
        guard let button = statusItem?.button else { return }
        button.wantsLayer = true
        guard let layer = button.layer else { return }
        let key = "autoconnect.breathing"
        let wanted = on && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if wanted == (layer.animation(forKey: key) != nil) { return }

        if wanted {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.3
            pulse.duration = 1.0
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pulse.isRemovedOnCompletion = false
            layer.add(pulse, forKey: key)
        } else {
            layer.removeAnimation(forKey: key)
        }
    }

    @objc private func paramsChanged() {
        apply(phase: vpn.phase)
    }

    @objc private func appDidResignActive() {
        guard !isPinned, popover.isShown else { return }
        popover.performClose(nil)
    }

    /// Opens the panel, or closes it when it is already open.
    ///
    /// Clicking the icon with the panel open takes key focus from the popover, and AppKit closes a
    /// transient popover on that before the click reaches this method. Asking `isShown` then says
    /// closed, and the click that meant "close" opened it straight back up. So a close that a
    /// press on the icon caused, moments ago, counts as this click's answer.
    @objc private func toggle() {
        let closedByThisPress = iconPressClosedPanelAt.map {
            ProcessInfo.processInfo.systemUptime - $0 < 0.5
        } ?? false
        iconPressClosedPanelAt = nil

        if popover.isShown {
            popover.performClose(nil)
            // That close asked the delegate too, with the pointer on the icon.
            iconPressClosedPanelAt = nil
            return
        }
        if closedByThisPress { return }

        // Always reopen on the list; a half-filled form left over from last time is not what
        // someone reaching for a code wants to see.
        state.route = .list

        show()
    }

    private func show() {
        guard let button = statusItem?.button else { return }

        // A menu bar app is not active by default, and an inactive app's controls refuse first
        // responder, which would make anything typeable in the panel untypeable.
        //
        // Asked of the app, not guessed from its windows. An open window used to be taken for an
        // active app, but a sign-in window that opened by itself leaves the app in the background,
        // and the panel then came up with a first click that did nothing.
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    /// Brings the panel back after a system window stole focus, so a scan ends with the new
    /// account visible rather than with an empty menu bar.
    ///
    /// It shows again from scratch even when the panel never went away. AppKit installs the
    /// event monitors that dismiss a transient popover at show time, so one that was pinned
    /// open while shown would otherwise keep ignoring clicks elsewhere for the rest of its life.
    private func reopen() {
        if popover.isShown { popover.close() }
        show()
    }
}

extension StatusItemController: NSPopoverDelegate {
    /// Never refuses. Refusing the close a press on the icon starts leaves the panel open but no
    /// longer key, and the icon stops answering clicks altogether.
    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        if let frame = statusItem?.button?.window?.frame, frame.contains(NSEvent.mouseLocation) {
            iconPressClosedPanelAt = ProcessInfo.processInfo.systemUptime
        }
        return true
    }

    func popoverWillShow(_ notification: Notification) {
        state.setPanelVisible(true)
    }

    func popoverDidClose(_ notification: Notification) {
        state.setPanelVisible(false)
    }
}
