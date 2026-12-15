<p align="center">
  <img src="Icons/readme/appicon-256.png" width="128" alt="AutoConnect">
</p>

<h1 align="center">AutoConnect</h1>

<p align="center"><b>Cisco AnyConnect, without AnyConnect.</b></p>

<p align="center">
  A native macOS menu-bar app that signs into a Cisco SAML gateway in a web view it owns,
  <br>feeds it a TOTP code it generates itself, and brings the tunnel up with openconnect.
</p>

<p align="center">
  <a href="https://github.com/sirpooya/AutoConnect/releases/latest"><img alt="Download" src="https://img.shields.io/badge/DOWNLOAD-.ZIP-2563eb?style=for-the-badge&labelColor=555555"></a>
  <a href="https://github.com/sirpooya/AutoConnect/releases/latest"><img alt="Release" src="https://img.shields.io/github/v/release/sirpooya/AutoConnect?style=for-the-badge&label=RELEASE&color=2563eb&labelColor=555555"></a>
  <img alt="macOS 14 Sonoma and later" src="https://img.shields.io/badge/macOS-14%20SONOMA%2B-000000?style=for-the-badge&logo=apple&logoColor=white&labelColor=555555">
  <img alt="Free" src="https://img.shields.io/badge/FREE-22c55e?style=for-the-badge">
</p>

---

Built with Apple frameworks only. It is two halves sharing a Keychain and a crypto layer. The
connector drives the SAML login in a `WKWebView` it owns, captures the session token, and hands it
to `openconnect`, showing live status, the assigned IP, and a countdown to expiry. The
authenticator is a full RFC 6238 TOTP client, and it feeds its own code into that login: the name
is the point, a connect takes no typing.

Secrets live in the Keychain. There is no account, no sync, and no telemetry of any kind. The gateway protocol is documented in the Connecting section below.

## Download

Each tag on [Releases](https://github.com/sirpooya/AutoConnect/releases) carries an
`AutoConnect-<version>.zip` built by GitHub Actions from a clean checkout. It is universal, so it
runs on Apple Silicon and Intel.

The published releases are **signed with an Apple Development certificate, not notarised**. The
certificate is what lets an update keep reading the Keychain without asking for your password
again (an ad-hoc signature changed with every build, so every update asked). macOS quarantines browser
downloads of these releases, so clear that flag once:

```bash
unzip AutoConnect-1.2.0.zip
xattr -dr com.apple.quarantine AutoConnect.app
mv AutoConnect.app /Applications/
open /Applications/AutoConnect.app
```

Downloading with `curl` instead of a browser skips the quarantine flag entirely, so the `xattr`
line is only needed for a browser download.

**It is menu-bar only.** There is no Dock icon and no window, so after opening it, look for the
icon in the menu bar rather than waiting for something to appear.

Once it is installed, it updates itself: Settings > About has a Check Now button, and the app also
checks daily in the background. That download is verified against a signing key of its own rather
than by Apple, so the version you get is the one that was built and signed here even though the zip
is unnotarised. See [Updates](#updates).

The bundled OpenConnect and the one-time password setup are in the current source. Published
versions before them use the VPN setup instructions for their release.

## Build and run

```bash
swift test              # 224 tests, including every RFC 6238 Appendix B vector
./Scripts/make-app.sh   # produces build/AutoConnect.app, signed
open build/AutoConnect.app
```

The build downloads and verifies the bundled VPN components the first time. Once the app is
open, click **Allow…** in the menu bar panel and enter your Mac password once. See [Administrator access](#administrator-access).

For a build with the tuning playground and its footer button:

```bash
CONFIG=debug ./Scripts/make-app.sh
```

To keep it around:

```bash
cp -R build/AutoConnect.app /Applications/
```

To quit:

```bash
osascript -e 'quit app "AutoConnect"'
```

The app is menu-bar only (`LSUIElement`), so it has no Dock icon and no main window. Look for the
lock icon in the menu bar.

### Signing

`make-app.sh` uses the first `Apple Development` identity it finds. Keep the identity stable so
macOS keeps recognising the app for Keychain access. An ad-hoc build works too, VPN included:
the one-time setup needs no signature.

Override it explicitly if needed:

```bash
SIGN_IDENTITY="-" ./Scripts/make-app.sh          # ad-hoc
SIGN_IDENTITY="Developer ID Application: ..." ./Scripts/make-app.sh
```

Signing has one consequence that is easy to miss: **an ad-hoc signature cannot carry the hardened
runtime here.** The hardened runtime enables Library Validation, which requires every library loaded
into the process to share the main binary's Team ID, and an ad-hoc signature has no Team ID at all.
An ad-hoc build with the flag set therefore cannot load `Sparkle.framework` and dies in `dyld`
before any code runs. `make-app.sh` drops the flag for ad-hoc signatures and keeps it for real
identities, where the app and Sparkle are signed alike.

### Releasing

Pushing a `v*` tag runs [.github/workflows/release.yml](.github/workflows/release.yml), which
tests, builds, verifies, launches, signs the zip for Sparkle, attaches it to that tag's release and
commits the new [appcast.xml](appcast.xml) entry to `main`. The version comes from the tag rather
than from the script:

```bash
VERSION=1.2.0 ./Scripts/make-app.sh       # stamp a version other than the default
REQUIRE_ICON=1 ./Scripts/make-app.sh      # fail rather than fall back to the generic icon
```

Compiling `Icons/AppIcon.icon` needs `actool` from Xcode 26 or newer; locally a missing one is
only a warning, but a release must not quietly ship the generic icon.

**The build is always universal, and not only for Intel support.** Passing more than one `--arch`
is what moves SwiftPM onto XCBuild, and the two build systems generate different `Bundle.module`
accessors. The native one looks in the `.app` root and then in an absolute `.build` path baked in
at compile time; the XCBuild one looks in `Contents/Resources`, which is where `make-app.sh` puts
the resource bundle. A native build therefore resolves its resources only through the build
directory of the machine that compiled it: it runs there and traps at launch everywhere else.

That is how 1.0.0 shipped a bundle that opened for nobody, including its author. Being menu-bar
only, it died with no window and no dialog, so it read as "it does not open" rather than as a
crash. The workflow now unpacks the finished zip, moves `.build` out of the way, runs the app and
requires it to still be alive ten seconds later, which is the only check that would have caught
it. That same check is what catches a Sparkle framework `dyld` refuses to load.

### Updates

In-app updates use [Sparkle](https://sparkle-project.org), the only external dependency in the
package. `swift build` links it; `make-app.sh` copies `Sparkle.framework` into
`Contents/Frameworks`, signs it and the four nested programs it brings, and writes the feed keys
into the Info.plist. SwiftPM has no notion of embedding a framework in a bundle, so all of that is
the script's job.

The feed is [appcast.xml](appcast.xml) at the root of this repo, served raw from `main`. Each
release appends an entry pointing at the zip attached to that tag, and every zip is signed with an
EdDSA key whose public half is compiled into the app as `SUPublicEDKey`. Sparkle refuses any update
that key does not verify, which is what makes an unnotarised download safe to install: the transport
is not trusted, the signature is.

The private half lives in one Mac's login Keychain, under `https://sparkle-project.org`, and in the
repository secret `SPARKLE_PRIVATE_KEY` that the release workflow signs with. To read it out of the
Keychain for that secret:

```bash
# Exports the key already in the Keychain; without -x it would generate one, and a new key is
# exactly what must not happen here.
.build/artifacts/sparkle/Sparkle/bin/generate_keys -x sparkle-key.txt
gh secret set SPARKLE_PRIVATE_KEY < sparkle-key.txt
rm sparkle-key.txt
```

**Replacing that key strands every copy already installed**, in the same way that changing the
bundle identifier strands the Keychain items: those copies verify against the old public key and
refuse everything signed with the new one, so the only way back is a manual download.

Two behaviours are specific to this app, and both live in
[UpdateController.swift](Sources/AutoConnect/Updates/UpdateController.swift):

- **Background checks are refused while a tunnel is up or being built.** Installing an update
  restarts the app, and quitting takes `openconnect` down with it, so a scheduled check that
  surfaced an update mid-session would be offering a button that drops the connection. A check the
  user asked for is allowed: they are standing right there, and Sparkle asks before it installs.
- **Sparkle's own windows claim the activation policy.** An `.accessory` app cannot take key focus,
  so its alerts would open unfocused behind whatever is in front. They go through `WindowActivation`
  rather than setting the policy directly, so Settings being open at the same time cannot leave the
  app stuck as `.regular`.

Under `swift run` there is no Info.plist and therefore no feed, so the updater is not started at
all and About says so rather than offering a button that does nothing.

## Using it

**Add an account** from the `+` menu:

- *Scan Region of Screen* drags a selection box over an on-screen QR code. This shells out to
  `/usr/sbin/screencapture -i`, which the system draws itself, so the app never needs Screen
  Recording permission.
- *Scan with Camera* opens a live preview and reads a code held up to the Mac's camera, which is
  the path for a code on someone else's screen or on paper. macOS asks for camera permission the
  first time; if it is refused, the window says so and offers a button through to the right pane
  of System Settings. The camera runs only while that window is open.
- *Open QR Image* picks a saved screenshot or enrollment image.
- *Paste otpauth:// Link* reads a URI from the clipboard.

Every one of them reads the secret from the QR code the issuer produced. Typing a Base32 seed by
hand was offered and removed: a mistyped character produces codes that look right and are
rejected, with nothing on screen to say why.

You can also drag a QR image file straight onto the panel.

**Copy a code** by clicking anywhere on its row. The digits turn green and the ring shows
"Copied" for a moment.

**Edit or delete** with a right-click on any row. Deleting asks for confirmation and removes the
secret from the Keychain permanently.

Each row shows a countdown ring that turns amber in the last third of the period and red in the
final five seconds. Accounts using non-default settings (anything other than SHA1 / 6 digits /
30 seconds) show those settings next to the issuer, so a mismatched code is easy to diagnose.

## Layout

```
Sources/
  AutoConnectCore/              # pure logic, no UI, all of it unit tested
    Crypto/                 # Base32 (RFC 4648), TOTP (RFC 6238 + 4226)
    Models/                 # Account + otpauth:// parsing, VPNProfile
    Storage/                # AccountStoring, KeychainStore, VPNSettingsStore,
                            # LoginKeychain, LegacyMigration
    VPN/                    # ConfigAuthXML, GatewayClient, OpenConnectRunner,
                            # ReconnectPolicy, StatusNotification, TunnelStats
  AutoConnect/                  # the app
    StatusItemController.swift   # NSStatusItem + NSPopover
    AppState.swift               # accounts, ticker, code cache, clipboard
    WindowActivation.swift       # counted activation-policy switching
    QR/                          # Vision barcode detection
    VPN/                         # VPNController, SAMLLoginController, LoginFormFiller
    Notifications/               # VPNStatusNotifier, the delivery half of the banners
    Updates/                     # UpdateController, the Sparkle updater and its two rules
    Views/                       # panel, VPN section, chart, rows, forms, settings
    Playground/                  # dev-only tuning window
Tests/AutoConnectCoreTests/     # 224 tests
```

A Swift package rather than an Xcode project, so `swift test` runs the whole suite from the
terminal, and `Scripts/make-app.sh` wraps the executable into the `.app` bundle a menu-bar app
needs. Two deviations from the layout sketched in CLAUDE.md, both deliberate and documented there:
the split into a core library plus an app target, and `NSStatusItem` in place of `MenuBarExtra`
(which gives no control over where its window lands).

## How secrets are stored

One Keychain generic-password item per account:

| Field | Contents |
|---|---|
| `kSecAttrService` | `com.pooya.AutoConnect.accounts` |
| `kSecAttrAccount` | the account's UUID |
| `kSecAttrComment` | JSON metadata: issuer, label, algorithm, digits, period, sort index |
| `kSecValueData` | the raw TOTP secret |
| `kSecAttrAccessible` | `kSecAttrAccessibleWhenUnlocked` |

Metadata sits in an attribute rather than in the payload for a specific reason: listing accounts
requests attributes only, so secrets are never loaded just to draw the menu. A secret is read
only at the moment a code is generated, and generated codes are cached for the remaining
lifetime of their 30-second step, so the Keychain is touched roughly once per account per period
instead of once per second.

Nothing is written to `UserDefaults` or to any plist. Secrets are never logged.

### Carried over from the old name

The app used to be called MacAuth, and three identifiers had that name inside them: the two
Keychain services, the bundle identifier `com.pooya.MacAuth` (which is what decides the
preferences domain `UserDefaults.standard` reads), and the `macauth.` prefix on every defaults
key. All three decide where data lives, so renaming them alone would have left a working app
pointed at empty storage, with the accounts looking deleted.

`LegacyMigration` handles it on first launch, once: it re-tags each Keychain item's
`kSecAttrService` in place, keeping the secret and its access control intact, and copies every
`macauth.`-prefixed default out of the old preferences domain under the new prefix. A value
already set since the rename is left alone. On a Mac that never ran the old app it does nothing.

It also rewrites the leading `MacAuth` in each item's `kSecAttrLabel` and `kSecAttrDescription`.
Nothing reads those, since an item is addressed by service and account, but they are the two parts
macOS quotes back at the user: the label names the item in the panel asking permission to read it,
and the description is the "Kind" column in Keychain Access. Left stale, the app asks for
permission under a name the user has never heard of. That step is recorded under its own key, so a
Mac that migrated before it existed still gets it, and the key is only set once nothing is left to
rename, so a denied prompt is retried rather than remembered as done.

Two things it cannot do anything about, both one-time and both harmless:

- macOS asks once more for Keychain access, because the item's access control names the app that
  created it and the bundle identifier is part of that name. Choose "Always Allow".
- A login item registered under the old bundle identifier stays behind as a stale entry in System
  Settings, Login Items. Toggle "Launch at login" off and on to replace it.

The migration can be deleted once no machine is still carrying MacAuth-era data.

## The VPN half

Settings (Cmd+comma, or the footer button) configures everything; nothing is hardcoded:

| Setting | Purpose |
|---|---|
| Address, Group | The gateway and its tunnel group, as AnyConnect's dropdown shows them |
| Certificate SHA1 | Pins the gateway, which typically has no publicly trusted signer |
| Username | Typed into the identity provider's form |
| Password | Stored in the Keychain, never in a plist |
| OTP from | Which authenticator account supplies the one-time code |
| Reconnect automatically | Renews before expiry, restores after a drop or network change |
| Block internet while reconnecting | Pauses internet access while AutoConnect restores the VPN |
| Notify on VPN status changes | Banners for connect, disconnect, and trouble. Off until switched on |
| Launch at login | Registers a login item via `SMAppService` |
| openconnect | Shows the version bundled with AutoConnect |

Connecting runs four steps: ask the gateway how to authenticate, log in through a `WKWebView` this
app owns, trade the resulting SAML token for a session token, then hand that to `openconnect` over
stdin.

While connected the panel shows the gateway, the assigned address, a countdown to session expiry,
and behind a disclosure a throughput chart plus traffic, transferred, uptime, transport, interface
and MTU. Counters come from `netstat`, sampled only while that block is open.

With automatic reconnect on, that countdown is not meant to reach zero. `ReconnectPolicy` renews
five minutes before the gateway's hard expiry, which takes the tunnel down and brings it back with
a fresh session, so the countdown jumps back to a full session rather than running out. A minute or
less on the clock therefore means the renewal did not take. Retries come every three seconds with
no countdown, and a network coming back retries at once. A gateway that cannot be reached (offline,
timeout, no route) is retried for as long as it takes; only a gateway that answers and refuses five
times in a row stops the retries, and the panel says why. Switching the VPN on while offline works
the same way: it waits for the network, and with blocking on, the internet stays blocked until the
tunnel is up. With automatic reconnect off, the session simply expires and openconnect exits.

### Status notifications

Off until switched on in Settings, General. One switch, and flipping it on is what asks macOS
for permission. It covers the three moments worth hearing about, meaning the VPN connecting,
disconnecting, and dropping and reconnecting. Banners are silent, and each one replaces the last
rather than stacking.

Only changes in whether the machine is on the VPN are announced: the steps of a connect are not,
the same state twice running says so once, and an automatic renewal, which takes the tunnel down
in order to bring it back, stays quiet unless it fails.

Notifications need the packaged `build/AutoConnect.app`. Under `swift run` there is no bundle
identifier, `UNUserNotificationCenter` would trap, and the app says so instead.

### Two safety properties worth knowing

**AutoConnect shuts down its own tunnel.** Its OpenConnect carries a pid-file marker, and shutdown
matches only that, so an OpenConnect you started yourself is left alone.

**Autofill never fails closed.** The injected script reports what the page is asking for and the
app answers with one value; the password is only ever sent to an HTTPS origin reached by following
redirects from the gateway's own login URL. When a field cannot be found, or the page reports an
error, autofill stops and the window stays open for you to finish by hand.

### Administrator access

Two things need administrator rights: starting the VPN (creating the tunnel and routing traffic
and DNS through it) and **Block internet while reconnecting**. One approval covers both.

Until it is set up, the menu bar panel shows this in place of the VPN row. Click **Allow…** and
enter your Mac password once. That installs the bundled OpenConnect in
`/Library/PrivilegedHelperTools/AutoConnect`, where only root can change it, and a sudo rule at
`/etc/sudoers.d/autoconnect` covering exactly what AutoConnect runs: that OpenConnect, stopping
it, clearing a stale route, and the block's `pfctl` commands. Updates don't ask again unless they
bring a new OpenConnect.

The tradeoff: anything running as you can use that rule to start OpenConnect as root. Remove it
any time with `sudo rm /etc/sudoers.d/autoconnect`.

The reconnect block allows DNS, DHCP, local network traffic, and the gateway and sign-in hosts.
Internet access resumes when the VPN is back. Cancelling a reconnect keeps the block, so connecting
again never exposes your address; to go online without the VPN, turn the block off in Settings.
Disconnecting a working VPN never blocks anything.

## Verifying correctness

The test suite covers all 18 RFC 6238 Appendix B vectors across SHA1, SHA256 and SHA512, the ten
RFC 4226 counter vectors, the RFC 4648 Base32 vectors, and the awkward real-world Base32 cases
(lowercase, missing padding, spaces, hyphens, impossible lengths). The Keychain tests run against
the real macOS Keychain using a throwaway service name.

The final check is human: add your real account and confirm the code matches whatever
authenticator you use today, in the same second.
