# Changelog

All notable changes to this project are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and
this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Entries accumulate under [Unreleased] as work lands, and move into a versioned
section when a release is cut.

## [Unreleased]

## [1.15.0] - 2026-12-31

> The VPN reconnects after a restart, shows its country as a flag, and switching it off always gives your internet back.

<!-- build: 23 -->

### Added
- Optional coloured status dot in the menu bar icon: green when connected, orange while connecting or reconnecting. Turn it on in Settings > General > Menu bar.
- A flag beside the connection name shows which country your traffic is leaving from: looked up again on every connect, and shown only while the VPN is connected.
- The menu bar icon gently fades in and out while the VPN is connecting or reconnecting, like the Personal Hotspot icon.
- The VPN switch remembers its position. If it was on when the Mac restarted, or when AutoConnect crashed, updated or quit, the VPN connects again the next time AutoConnect opens.

### Changed
- Switching the VPN off now gives you your internet back. With Block internet while reconnecting on, the block used to stay up after you switched off a VPN that had dropped, until you turned blocking off in Settings. Switching back on within a few seconds still keeps the internet blocked while you sign in.

### Fixed
- Apps that tried to connect while the internet was blocked could finish connecting outside the VPN once it came back, showing your real IP address. Those attempts are now refused at once, so apps reconnect through the VPN.
- Local servers such as localhost dev servers keep working while the internet is blocked during a reconnect.

## [1.14.0] - 2026-12-15

> A stuck VPN recovers by itself, there is a Try Again button, and the internet stays blocked until the VPN is really back.

<!-- build: 22 -->

### Added
- A Try Again button in the menu bar panel while the VPN is reconnecting or stuck. It starts a fresh connection right away, and the internet stays blocked if it was.

### Changed
- The connection log now shows the date, when the Mac slept and woke, and whether the sign-in window was visible.

### Fixed
- Updating no longer asks for the Mac password to set up the VPN again, unless the update ships a new OpenConnect version.
- Cancelling a stuck reconnect and connecting again no longer exposes your real IP. With Block internet while reconnecting on, the internet stays blocked until the VPN is back. Switching the VPN off and straight back on now blocks it while you sign in, too.
- The VPN no longer sits on Reconnecting for minutes when the connection freezes. After 15 seconds without a sign of life, AutoConnect starts a fresh session and opens the sign-in window.
- The sign-in window now opens in front of your other windows, so a reconnect that needs your password is no longer missed.
- The internet block no longer lifts before your traffic is really going through the VPN. On networks that block UDP, that left it open for about 14 seconds after every reconnect.
- A sign-in page that stays empty is replaced with a new one by itself, the window no longer closes while you are typing in it, and leaving a sign-in unanswered no longer stops the retries.
- Losing only the VPN's faster UDP channel no longer shows Reconnecting while the VPN is still working.
- Automatic retries no longer pop the menu bar panel open.

## [1.13.0] - 2026-12-13

> Reconnects recover on their own after sleep, a Wi-Fi switch or starting offline.

<!-- build: 21 -->

### Changed
- Switching the VPN on while offline no longer fails: it waits for the network and connects as soon as it can, blocking the internet meanwhile if blocking is on.

### Fixed
- The menu bar panel no longer flashes the Allow prompt for a moment when the app is already set up.
- Switching to another Wi-Fi network while connected no longer leaves the menu bar saying Connected over a dead tunnel. The app now notices the change at once and starts a fresh session.
- Retries no longer count down or back off: the app checks every few seconds, and an unreachable gateway is retried until the network is back instead of giving up after a set number of tries.
- The VPN no longer stays stuck on Reconnecting after the Mac wakes or the network returns: if the tunnel has not recovered within 10 seconds, a fresh session starts.

## [1.12.0] - 2026-12-04

> **New: Block internet while reconnecting.** If the VPN drops, no app can go online until AutoConnect has it back. Plus: no more Terminal commands to set AutoConnect up.

![Block internet while reconnecting](release-notes/kill-switch-b.jpg)

### Added
- **Block internet while reconnecting.** Turn it on in Settings > General. If the VPN drops, nothing can reach the internet until AutoConnect has the tunnel back, so no app goes online without the VPN. The block lifts the moment the tunnel returns or you disconnect.

### Changed
- No more Terminal commands. AutoConnect now includes OpenConnect. The first time, the menu bar panel asks you to click Allow and enter your Mac password once; that sets up both connecting and blocking, and updates don't ask again.
- Simpler Settings: shorter notes for reconnects, notifications and updates, and the OpenConnect version has moved to the bottom of General.
- The connection log now includes what OpenConnect printed, so a connect that stalls shows where. Its copy button in About now reads Copy to Clipboard.
- AutoConnect notices a dropped network straight away and shows Reconnecting within a second, instead of up to a minute later.

### Removed
- The Report Issue button under a connection error and the Report with log button in About. Copy Log is still there.

### Fixed
- Connecting no longer tries to write the VPN's DNS servers into your Wi-Fi or Ethernet settings, or blank them out on disconnect. VPN DNS is still set the normal way and works as before.

## [1.10.0] - 2026-10-28

> Gateway certificate renewals no longer break connecting, plus clearer errors and settings fixes.

### Changed
- When the VPN gateway renews its certificate, AutoConnect now accepts the new one by itself and updates the saved pin, as long as a public certificate authority vouches for it under the gateway's own address. You no longer have to Forget and Detect in Settings. With notifications on, a banner says it happened.

### Removed
- The Remove button beside a saved VPN password. Typing a new password replaces the saved one, and deleting the connection removes it.

### Fixed
- The diagnostic log no longer grows without limit. It used to write a line every few seconds while connected and had reached several megabytes; it now records only real changes and starts a fresh file once it passes 512 KB.
- Clicking the menu bar icon while the panel is open now closes it, instead of closing it and opening it again straight away.
- With the panel open, the "VPN connected" banner no longer arrives while the panel still reads "Starting tunnel...". The status line now catches up within one step's time of the real state instead of replaying every step of a fast connect at length.
- The Copy button next to the connection log now uses the same blue as the link beside it.
- A gateway certificate that does not match the pin is now reported as a certificate change, with what to do about it, instead of "Could not reach the gateway: cancelled". It also no longer retries over and over.
- The warning beside a connection that can't connect yet now shows a tooltip naming what's missing, and it's much easier to hover.

## [1.9.2] - 2026-10-13

### Fixed
- The Dock icon no longer stays after a sign-in window closes; if it is ever left behind, it now goes away within a few seconds.
- AutoConnect no longer freezes during a session renewal. A route check that never answered could hang the app until it was force-quit; system tools now get a few seconds and then the connect carries on.
- The app no longer burns CPU with the panel closed or stalls the menu bar during a reconnect. The panel's clocks, countdown animation, status shimmer and traffic statistics now pause while it is shut, and the statistics no longer make the app wait on netstat.
- "Retrying in" now counts down. It used to freeze at whatever it read when the tunnel dropped.

## [1.9.1] - 2026-09-24

### Fixed
- The "VPN connected" notification no longer arrives while the open menu bar panel still says "Authenticating...". With the panel open, the banner waits until the panel shows the connection too.

## [1.9.0] - 2026-09-21

### Added
- Autofill now answers the identity provider's authentication-method step, picking password sign-in so a connect still needs no typing when the provider asks how you want to sign in.

## [1.8.0] - 2026-09-19

### Added
- Copy Log and Report with log in Settings > About, so the log can be handed over at any time rather than only while a failure is on screen.

### Fixed
- The update dialog now shows what changed. It was showing a raw "**Full Changelog**: https://..." link, because releases published GitHub's generated notes and Sparkle renders that field as HTML rather than markdown. Release notes now come from the changelog and are converted to HTML.
- Detect now picks a tunnel group that can actually sign in. It took whichever group the gateway listed first, so on a gateway whose first entry is a password group every new connection was pointed at a group this app can never connect to, and nothing said so until a connect failed later. Each group is now asked how it signs in, and the one that uses the browser is kept.
- The tunnel group can be changed after setup. The picker only appeared immediately after a Detect and turned back into plain text when the window was reopened, which left anyone on the wrong group with no way off it. The group list is now saved with the connection.
- A gateway that refuses for a reason the app understands now says so. Failures like a tunnel group that does not offer browser sign-in were reaching the screen as "The operation couldn't be completed. (ConfigAuth.ParseError error 2.)", because the written explanation was invisible to the system's error text.

## [1.7.0] - 2026-09-19

### Added
- Copy Log and Report Issue, next to the error in the VPN row. Report Issue opens a GitHub issue with the log, the app version and the macOS version already filled in.

### Changed
- The diagnostic log now records why an attempt failed, which gateway it was dialling and which openconnect binary it used. It previously recorded only the sequence of states, which said no more than the panel already showed.

### Fixed
- Authenticator accounts added from a QR code whose enrollment page escaped its own query string are now named correctly, instead of showing the issuer as "Example&algorithm=SHA1&digits=6&period=30". A code whose secret swallowed the query this way can now be added at all.
- A connect that fails before a tunnel has ever come up now shows what went wrong, instead of silently retrying. Asking to connect was being treated as having connected, so a first attempt that failed on something settled, such as a missing sudo rule, went onto the automatic retry ladder rather than onto the screen. When retries do run out, the message now leads with the cause rather than only the number of attempts.

## [1.6.1] - 2026-09-11

### Fixed
- A rejected sign-in is no longer retried. Wrong credentials or an unexpected certificate now stop the connect and say so, instead of being redialled, which spent the account's lockout attempts on a password the gateway had already refused.
- The sign-in window's web process is now torn down when the window closes. Repeated sign-in attempts left their web processes alive for about half a minute each, and enough of them overlapping drove the app into memory pressure and froze it.

### Security
- Autofill now types the password and one-time code only into the gateway or the identity provider it hands off to. Every host the sign-in passed through used to be trusted, and the check was made against a host that had just been added to that set, so it could never refuse: a single open redirect anywhere in the chain was enough to have the credentials typed into the page it pointed at.
- The injected form scanner now runs in an isolated JavaScript world. It shared the page's world before, so a hostile or compromised page in the sign-in chain could replace the function the password is passed to and read it.
- The sign-in window now refuses to continue over plain `http://`. App Transport Security is relaxed for the whole app, because gateway certificates are privately signed, and that relaxation applied to the sign-in webview as well.
- A tunnel is adopted only when the process behind it is running as root. Adoption matched on a command line, which anything on this Mac can put a marker string into, so an unprivileged process could make the menu bar show a connected VPN with no tunnel behind it.
- A malformed account-export QR code no longer crashes the app. A length field larger than `Int` can hold reached a conversion that traps rather than throws, so a crafted QR code killed the process instead of being reported as unreadable.
- Copied one-time codes are marked concealed, so clipboard managers that honour the convention keep them out of their history.

## [1.6.0] - 2026-08-30

### Added
- The menu bar panel now shows a live countdown to the next automatic reconnection attempt, with the attempt number and the reason the last one failed. A drop with no internet says "Waiting for network" instead of sitting silently on "Failed".

### Fixed
- A tunnel that openconnect drops and rebuilds by itself in under a few seconds no longer posts a bare "VPN connected" banner out of nowhere. A drop now waits three seconds before it is announced, so a blip the tunnel settles on its own passes in silence, and a real outage still says it is reconnecting before it says it is back.
- A tunnel that dropped while automatic retries were queued no longer reads as "Failed". That state is now reserved for the point where the app has really stopped trying, and a transient drop no longer posts a "VPN failed" notification ahead of the reconnection one.

## [1.5.0] - 2026-08-23

### Changed
- Automatic retries now allow six attempts, backing off 30s, 1m, 2m, 4m and 8m, so a recovery window of about a quarter of an hour outlasts a Wi-Fi handover or a captive portal. Attempts made while there is no network at all are held rather than counted.

### Fixed
- Automatic reconnection no longer gives up during a brief network outage. A recovering network is reported several times over, and each report was counted as a failed retry while also cancelling the retry the previous one had queued, so the budget ran out after roughly ninety seconds without a single attempt having been made. Only an attempt that was really made and really did fail now counts.
- The app no longer declares a connection failed while openconnect is recovering the tunnel on its own. Its own retries keep the session and usually succeed, so they are now waited out rather than taken over.
- A connect attempt that fails before the tunnel starts, a gateway that times out being the ordinary case, now schedules a retry instead of simply stopping.

## [1.4.2] - 2026-08-23

### Fixed
- Scanning a QR code with the camera crashed the app immediately. The camera was being asked for barcode types macOS does not offer, which threw an error Swift cannot catch; decoding now goes through Vision, the same way the screen and image paths already did.
- Camera scanning was blocked outright on a signed build, reporting that macOS was blocking the camera with nothing to switch on in System Settings. The app now carries the camera entitlement the hardened runtime requires.
- The camera permission prompt could open behind the scan window, leaving a black window that never did anything. Permission is now settled before the window appears.

## [1.4.1] - 2026-08-23

### Added
- Scan an authenticator QR code with the Mac's camera, alongside the existing screen, image and pasted-link paths.
- Google Authenticator export QR codes (otpauth-migration://), which carry several accounts at once.

### Fixed
- A backticked "swift run" in the Info.plist heredoc hung the build.

## [1.3.0] - 2026-08-21

### Changed
- A session renewal near expiry now announces itself as renewing. It used to be silent unless it failed, which read as an unexplained gap in connectivity.

### Fixed
- Auto-reconnect rebuilds the session at expiry instead of reporting it as a disconnection.

## [1.2.0] - 2026-08-20

### Changed
- Status notifications are now a single switch covering connect, disconnect and reconnect, instead of one row per kind.

### Removed
- Typing a Base32 secret by hand. Every account is now added by reading the issuer's QR code, because a mistyped character produces plausible codes that are silently rejected.

## [1.1.0] - 2026-08-19

### Added
- In-app updates through Sparkle, with a Check Now button and an automatic-checks switch in About. Background checks are refused while a tunnel is up.

