import AppKit
import AutoConnectCore
import WebKit

/// Performs the gateway's SAML login in a `WKWebView` this app owns, and returns the token
/// cookie the gateway then trades for a session token.
///
/// This is the piece Cisco's own client makes impossible to automate: AnyConnect renders the
/// same page in an embedded webview with macOS secure input enabled, which blocks synthetic
/// keystrokes. In our own webview there is no such restriction, so B4 can fill the form.
///
/// The data store is deliberately **persistent**: the IdP's session cookie survives app
/// restarts, so a reconnect inside the IdP's own session window can skip the login entirely.
@MainActor
final class SAMLLoginController: NSObject {

    enum LoginError: LocalizedError {
        case cancelled
        case timedOut
        case tokenMissing(cookieName: String)
        case gatewayReportedError(String)
        case certificateRejected(expected: String, actual: String?)
        case navigationFailed(String, isNetwork: Bool = false)
        case pageStalled

        /// True for the failures another identical attempt cannot clear.
        ///
        /// A gateway that rejected the credentials will reject the same ones again, and every
        /// redial spends one of the corporate account's lockout attempts on a password already
        /// known to be wrong. Retrying it also builds a fresh `WKWebView` per attempt, which is
        /// what pushed WebKit into critical memory pressure on the main thread and hung the app.
        var isTerminal: Bool {
            switch self {
            case .gatewayReportedError, .certificateRejected:
                return true
            case .cancelled, .timedOut, .tokenMissing, .navigationFailed, .pageStalled:
                return false
            }
        }

        /// What this says about the gateway, for the retries.
        var failure: ReconnectPolicy.Failure {
            switch self {
            case .timedOut, .pageStalled, .navigationFailed(_, isNetwork: true):
                return .unfinished
            case .cancelled, .tokenMissing, .gatewayReportedError, .certificateRejected,
                 .navigationFailed:
                return .refused
            }
        }

        var errorDescription: String? {
            switch self {
            case .cancelled:
                return "Sign-in was cancelled."
            case .timedOut:
                return "Sign-in timed out."
            case .tokenMissing(let cookieName):
                return """
                    Sign-in finished but the gateway did not set its \(cookieName) cookie. \
                    Try again.
                    """
            case .gatewayReportedError(let message):
                return "The gateway rejected the sign-in: \(message)"
            case .certificateRejected(let expected, let actual):
                return """
                    The sign-in page presented an unexpected certificate. \
                    Expected \(expected), got \(actual ?? "none").
                    """
            case .navigationFailed(let detail, _):
                return "The sign-in page could not be loaded: \(detail)"
            case .pageStalled:
                return "The sign-in page did not open."
            }
        }
    }

    private let authRequest: ConfigAuth.AuthRequest
    private let profile: VPNProfile
    private let timeout: TimeInterval
    private let filler: LoginFormFiller?

    private var window: SignInWindow?
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<String, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var stallTask: Task<Void, Never>?
    private var hasFinished = false

    /// When the page last did anything, and how far it has got. See `watchForStall`.
    private var lastPageEvent = SuspendingClock.now
    private var hasStartedLoading = false
    /// True until the page being loaded is there to be read.
    private var isLoadingPage = true

    /// Whether the window is on screen yet, and whether it may wait to see if it is needed.
    private var isShown = false
    private let waitsForAutofill: Bool
    private static let autofillHeadStart: TimeInterval = 10

    /// Set when autofill has bowed out, so the reason can be shown next to the form instead of
    /// leaving the user wondering why nothing was typed.
    @Published private(set) var autofillNotice: String?

    /// The first host the gateway handed the login off to, which is the identity provider.
    /// Recorded so Settings can offer that site's saved password first, and for nothing else.
    private(set) var observedIdPHost: String?

    /// Every host the sign-in loaded anything from, pages and their scripts alike. The kill switch
    /// lets these through, because a reconnect has to sign in again with the internet blocked.
    private(set) var visitedHosts = Set<String>()

    init(
        authRequest: ConfigAuth.AuthRequest,
        profile: VPNProfile,
        credentials: LoginFormFiller.Credentials? = nil,
        isAutomatic: Bool = false,
        timeout: TimeInterval = 300
    ) {
        waitsForAutofill = isAutomatic && !(credentials?.password ?? "").isEmpty
        self.authRequest = authRequest
        self.profile = profile
        self.timeout = timeout
        self.filler = credentials.map {
            LoginFormFiller(credentials: $0, initialHost: authRequest.loginURL.host)
        }
        super.init()
    }

    /// Shows the login window and resolves with the SAML token once the gateway sets it.
    func obtainSSOToken() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            presentWindow()
            watchForStall()

            timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(self?.timeout ?? 300))
                // Not under somebody's hands: what they were typing would be lost, and the rest of
                // it would go to whatever app comes forward.
                while !Task.isCancelled, self?.isBeingUsed == true {
                    try? await Task.sleep(for: .seconds(5))
                }
                guard !Task.isCancelled else { return }
                self?.finish(with: .failure(LoginError.timedOut))
            }
        }
    }

    /// Abandons a sign-in that is still on screen, because something outside it has decided the
    /// connect is over.
    ///
    /// Disconnect cancels the task awaiting this login, and that alone does nothing: the task is
    /// suspended on a `CheckedContinuation` waiting for a cookie, which cancellation does not
    /// touch. So the window sat there after a disconnect with nothing left to hand its token to.
    func cancel() {
        guard !hasFinished else { return }
        DiagnosticLog.write("login: cancelled from outside, closing the sign-in window")
        finish(with: .failure(LoginError.cancelled))
    }

    /// Ends a sign-in whose page is never going to appear, so it can be tried again in a new window.
    ///
    /// WebKit times out its own requests, but only once it has made one, and not reliably then: a
    /// webview whose network process is stuck never starts and reports nothing, and a page that
    /// went quiet after the password was sent has sat there for four minutes.
    private func watchForStall() {
        lastPageEvent = SuspendingClock.now
        let policy = ReconnectPolicy()
        stallTask = Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(1), clock: .suspending)
                guard let self, !Task.isCancelled, !self.hasFinished else { return }
                let quiet = self.lastPageEvent.duration(to: SuspendingClock.now) / .seconds(1)
                guard self.isLoadingPage,
                      policy.isPageStalled(hasStarted: self.hasStartedLoading, quiet: quiet)
                else { continue }
                DiagnosticLog.write(
                    "login: the page \(self.hasStartedLoading ? "went quiet" : "never started loading") "
                        + "for \(Int(quiet))s"
                )
                self.finish(with: .failure(LoginError.pageStalled))
                return
            }
        }
    }

    /// Logs something the page did, and notes that it is alive.
    private func pageDid(_ event: String) {
        lastPageEvent = SuspendingClock.now
        DiagnosticLog.write("login: \(event)")
    }

    // MARK: - Window

    private func presentWindow() {
        let configuration = WKWebViewConfiguration()
        // Persistent, so the IdP remembers this browser between launches.
        configuration.websiteDataStore = .default()

        if filler != nil {
            // Injected at document end on every frame, since IdPs commonly render the form inside
            // one. The script only reads shape and applies values it is handed; it carries no
            // secret of its own.
            //
            // In a client world rather than the page's own. The two share the DOM, which is all
            // the script needs, but not their globals: the page cannot see `window.__autoconnect`
            // and cannot replace `fill`. In the page world it could, and since Swift passes the
            // password to that function as an argument, replacing it was enough to read it.
            configuration.userContentController.addUserScript(
                WKUserScript(
                    source: LoginFormFiller.userScript,
                    injectionTime: .atDocumentEnd,
                    forMainFrameOnly: false,
                    in: LoginFormFiller.contentWorld
                )
            )
        }

        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 520, height: 640),
            configuration: configuration
        )
        webView.navigationDelegate = self
        // The IdP may serve a page that expects a real browser.
        webView.customUserAgent = nil
        self.webView = webView

        let window = SignInWindow(
            contentRect: webView.frame,
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Sign in to \(profile.tunnelGroup)"
        window.contentView = webView
        window.center()
        window.delegate = self
        window.isReleasedWhenClosed = false
        self.window = window

        Task { @MainActor in
            await purgeStaleGatewayCookies()
            self.lastPageEvent = SuspendingClock.now
            self.webView?.load(URLRequest(url: self.authRequest.loginURL))
        }
    }

    /// Puts the window on screen, once there is something on it.
    ///
    /// Not before: a page that cannot load would otherwise be an empty window blinking over
    /// everything at every retry. An attempt nobody asked for, with a password saved, waits longer,
    /// because it usually needs nobody at all.
    private func showWindow() {
        guard !isShown, !hasFinished, let window else { return }
        isShown = true

        // A menu-bar-only app is normally not focusable, so the policy has to change or the user
        // cannot type into the form. WindowActivation counts claims and restores accessory mode.
        WindowActivation.claim()

        // A reconnect opens this with nobody having clicked anything, and macOS then refuses to
        // bring the app forward: the window landed behind the others, or on another Space under a
        // full-screen app, and the user saw a VPN stuck on "Waiting for sign-in" and cancelled.
        // Floating, so clicking back into another app cannot bury it again.
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        logWindowState(after: .seconds(1))
    }

    /// Whether somebody typed or clicked in the window within the last minute.
    private var isBeingUsed: Bool {
        guard let lastInput = window?.lastInput else { return false }
        return lastInput.duration(to: .now) < .seconds(60)
    }

    /// Records whether the sign-in window can actually be seen, and whether it takes typing.
    private func logWindowState(after delay: Duration) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, let window = self.window else { return }
            DiagnosticLog.write(
                "login: window visible=\(window.occlusionState.contains(.visible)) "
                    + "key=\(window.isKeyWindow) app active=\(NSApp.isActive)"
            )
        }
    }

    /// Removes the gateway's token and error cookies before the login starts.
    ///
    /// The data store is persistent so the IdP remembers this browser, and the gateway's own
    /// cookies persist with it. A token left over from an earlier login looks exactly like one
    /// this login produced, so `checkForToken` captured it on the first navigation, before the
    /// user had signed in, and the auth-reply presented a spent token against a fresh `<opaque>`:
    /// the gateway answered "Single sign-on AnyConnect token verification failure" and every
    /// retry failed identically, because the stale cookie was still there. A stale error cookie
    /// is the same bug wearing the other outcome. Only these two are cleared; the IdP's session
    /// cookies are the whole point of a persistent store.
    private func purgeStaleGatewayCookies() async {
        guard let store = webView?.configuration.websiteDataStore.httpCookieStore else { return }

        var names: Set<String> = [authRequest.tokenCookieName]
        if let errorName = authRequest.errorCookieName { names.insert(errorName) }

        let cookies = await withCheckedContinuation { continuation in
            store.getAllCookies { continuation.resume(returning: $0) }
        }

        for cookie in cookies where names.contains(cookie.name) {
            DiagnosticLog.write("login: clearing stale \(cookie.name) from a previous sign-in")
            await withCheckedContinuation { continuation in
                store.delete(cookie) { continuation.resume() }
            }
        }
    }

    private func dismissWindow() {
        guard window != nil else { return }

        window?.delegate = nil
        window?.orderOut(nil)
        window = nil

        // Stop the page before dropping the reference. Releasing a WKWebView does not promptly
        // end its WebContent process: this app has no
        // `com.apple.runningboard.assertions.webkit` entitlement, so WebKit cannot take the
        // termination watchdog assertion and a still-loading webview lingers about thirty
        // seconds. Across a run of retries they overlap, and ten of them at ~140MB each is what
        // drove WebKit into critical memory pressure on the main thread.
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView?.load(URLRequest(url: URL(string: "about:blank")!))
        webView?.removeFromSuperview()
        webView = nil
        // Hand back the claim taken when the window opened.
        if isShown { WindowActivation.release() }
    }

    private func finish(with result: Result<String, Error>) {
        guard !hasFinished else { return }
        hasFinished = true

        timeoutTask?.cancel()
        timeoutTask = nil
        stallTask?.cancel()
        stallTask = nil
        dismissWindow()

        let continuation = self.continuation
        self.continuation = nil

        switch result {
        case .success(let token):
            DiagnosticLog.write("login: token captured (\(DiagnosticLog.describe(secret: token)))")
            continuation?.resume(returning: token)
        case .failure(let error):
            DiagnosticLog.write("login: finished with failure: \(error)")
            continuation?.resume(throwing: error)
        }
    }

    // MARK: - Token capture

    /// Looks for the token cookie, and for the gateway's error cookie, after every navigation.
    private func checkForToken() {
        guard let webView else { return }

        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            guard let self else { return }

            Task { @MainActor in
                let names = cookies.map(\.name).sorted().joined(separator: ", ")
                DiagnosticLog.write("login: cookies present [\(names)]")

                if let errorName = self.authRequest.errorCookieName,
                   let errorCookie = cookies.first(where: { $0.name == errorName }),
                   !errorCookie.value.isEmpty
                {
                    self.finish(with: .failure(
                        LoginError.gatewayReportedError(errorCookie.value)
                    ))
                    return
                }

                if let token = cookies.first(where: { $0.name == self.authRequest.tokenCookieName }),
                   !token.value.isEmpty
                {
                    self.finish(with: .success(token.value))
                }
            }
        }
    }

    /// Asks the page which hosts it loaded from. Navigation alone only sees the pages, and a
    /// sign-in page whose scripts and styles are blocked does not work.
    private func recordHosts(in webView: WKWebView) {
        if let host = webView.url?.host { visitedHosts.insert(host) }
        let script = """
            Array.from(new Set(performance.getEntriesByType('resource').map(function (e) {
                try { return new URL(e.name).hostname } catch (x) { return '' }
            })))
            """
        webView.evaluateJavaScript(script) { [weak self] result, _ in
            guard let hosts = result as? [String] else { return }
            Task { @MainActor in self?.visitedHosts.formUnion(hosts.filter { !$0.isEmpty }) }
        }
    }

    /// True once the browser has reached the URL the gateway nominated as the end of the flow.
    private func isFinalURL(_ url: URL?) -> Bool {
        guard let url else { return false }
        // Compare without query or fragment: the gateway appends state to this URL.
        return url.host == authRequest.loginFinalURL.host
            && url.path == authRequest.loginFinalURL.path
    }
}

// MARK: - Navigation

extension SAMLLoginController: WKNavigationDelegate {

    /// The page is there to be read. Earlier than `didFinish`, which waits for the last script on it.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        isLoadingPage = false
        guard waitsForAutofill else { return showWindow() }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.autofillHeadStart))
            self?.showWindow()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageDid("loaded \(DiagnosticLog.redact(webView.url))")

        // The cookie may be set before the nominated final URL is reached, so check on every
        // completed navigation rather than only at the end.
        checkForToken()
        recordHosts(in: webView)

        // The flow can end on a navigation that is still settling: keep typing into a webview
        // whose window has already gone and the log reads as a login continuing past its failure.
        guard !hasFinished, let filler else { return }

        // Every host reached by following the gateway's own login URL is part of the flow, so the
        // IdP's domain becomes trusted here rather than being hardcoded.
        filler.trust(host: webView.url?.host)

        // The first host that is not the gateway is the identity provider.
        if observedIdPHost == nil,
           let host = webView.url?.host,
           host != authRequest.loginURL.host {
            observedIdPHost = host
        }

        filler.onGiveUp = { [weak self] reason in
            self?.autofillNotice = reason
            self?.showWindow()
        }

        Task { @MainActor in
            // Single-page forms swap fields in without a navigation, so give the DOM a moment to
            // settle before deciding what the page is asking for.
            try? await Task.sleep(for: .milliseconds(350))
            await filler.advance(in: webView)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.targetFrame?.isMainFrame ?? true {
            hasStartedLoading = true
            isLoadingPage = true
            if let host = navigationAction.request.url?.host { visitedHosts.insert(host) }
        }
        pageDid("navigating to \(DiagnosticLog.redact(navigationAction.request.url))")

        // The app relaxes App Transport Security wholesale, because no gateway is known ahead of
        // time and the ones this exists for negotiate suites ATS refuses. That relaxation applies
        // to this webview too, so without a check here the sign-in would follow a plaintext hop
        // quite happily, and the token cookie the whole flow exists to collect would go on the
        // wire in the clear. The gateway is HTTPS and so is every identity provider; a redirect
        // to http:// is not a step of a sign-in worth completing.
        if navigationAction.request.url?.scheme?.lowercased() == "http" {
            decisionHandler(.cancel)
            finish(with: .failure(LoginError.navigationFailed(
                "The sign-in tried to continue over an unencrypted http:// connection, which "
                    + "would expose the session token. It was stopped."
            )))
            return
        }

        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if let response = navigationResponse.response as? HTTPURLResponse {
            pageDid(
                "response \(response.statusCode) from "
                    + "\(DiagnosticLog.redact(navigationResponse.response.url))"
            )
        }
        decisionHandler(.allow)
        if isFinalURL(navigationResponse.response.url) {
            checkForToken()
        }
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        report(navigationError: error)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        report(navigationError: error)
    }

    private func report(navigationError error: Error) {
        let nsError = error as NSError
        DiagnosticLog.write(
            "login: navigation error \(nsError.domain) \(nsError.code): \(nsError.localizedDescription)"
        )
        // Cancelled navigations are routine: redirects and our own teardown both produce them.
        guard nsError.code != NSURLErrorCancelled else { return }
        finish(with: .failure(LoginError.navigationFailed(
            error.localizedDescription,
            isNetwork: GatewayClient.ClientError.isUnreachable(error)
        )))
    }

    /// The page's own process died, which macOS does to one left open through a sleep or under
    /// memory pressure. What is left is an empty window that will never do anything again.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        DiagnosticLog.write("login: the page's process ended, leaving an empty window")
        finish(with: .failure(LoginError.pageStalled))
    }

    /// The gateway certificate has no trusted signer, so the pin is what establishes trust.
    /// The IdP is a normal public host and keeps standard system validation.
    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard
            challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
            let trust = challenge.protectionSpace.serverTrust
        else {
            return completionHandler(.performDefaultHandling, nil)
        }

        // Only the gateway is pinned. Anything else goes through system trust.
        let gatewayHost = profile.host.split(separator: ":").first.map(String.init) ?? profile.host
        guard challenge.protectionSpace.host.caseInsensitiveCompare(gatewayHost) == .orderedSame,
              let expected = profile.normalizedCertificateSHA1
        else {
            pageDid("system trust for \(challenge.protectionSpace.host) (not the pinned gateway)")
            return completionHandler(.performDefaultHandling, nil)
        }

        let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate] ?? []
        guard let leaf = chain.first else {
            return completionHandler(.cancelAuthenticationChallenge, nil)
        }

        let fingerprint = GatewayClient.sha1Fingerprint(of: leaf)
        pageDid(
            "pin check for \(challenge.protectionSpace.host) "
                + "\(fingerprint == expected ? "matched" : "MISMATCH (\(fingerprint))")"
        )
        if fingerprint == expected {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            finish(with: .failure(
                LoginError.certificateRejected(expected: expected, actual: fingerprint)
            ))
        }
    }
}

// MARK: - Window closing

extension SAMLLoginController: NSWindowDelegate {
    /// Covered or uncovered: by another window, a locked screen, a display going to sleep.
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window else { return }
        DiagnosticLog.write(
            "login: window \(window.occlusionState.contains(.visible) ? "visible" : "hidden")"
        )
    }

    func windowWillClose(_ notification: Notification) {
        finish(with: .failure(LoginError.cancelled))
    }
}

/// The sign-in window, which remembers when somebody last used it.
private final class SignInWindow: NSWindow {
    private(set) var lastInput: ContinuousClock.Instant?

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown, .leftMouseDown, .rightMouseDown: lastInput = .now
        default: break
        }
        super.sendEvent(event)
    }
}
