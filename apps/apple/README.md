# Happier for iOS & macOS (native)

A SwiftUI client for iPhone, iPad and Mac with Messages-style chats. It talks to the same
Happier server and end-to-end encryption as `apps/ui`, so sessions started from the CLI show up here.

## Layout

| Path | What |
| --- | --- |
| `HappierKit/` | Swift package: crypto, auth, HTTP/Socket.IO sync, transcript reducer. Testable with `swift test`. |
| `Happier/` | The multiplatform SwiftUI app. |
| `HappierWidgets/`, `HappierShare/` | Home Screen widgets and the share extension (iOS and macOS). |
| `HappierWatch/`, `HappierWatchWidgets/` | The Apple Watch app and its complications, embedded in the iPhone app. |
| `HappierScreenKit/` | Swift package for the remote screen's WebRTC side: the peer, the viewer session, the video surface and the Mac host's session rules. |
| `HappierScreenHost/` | Happier Screen, the Mac helper that serves the remote screen, embedded in the Mac app. |
| `project.yml` | XcodeGen spec; `Happier.xcodeproj` is generated and not committed. |

## Build

```sh
brew install xcodegen
cd apps/apple
xcodegen generate
open Happier.xcodeproj          # Run the "Happier" scheme on My Mac or an iPhone
(cd HappierKit && swift test)   # unit tests
(cd HappierKit && HAPPIER_LIVE_SERVER=https://api.happier.dev swift test --filter LiveServerTests)
```

## Oído

Oído (Settings › Oído, and the menu bar on the Mac) listens all day, keeps only speech, and sends
it in AAC chunks to the `oido` server on a chosen machine. The audio goes through the relay to that
machine's daemon (`daemon.bulkTransfer.upload.*`), which writes `<startMs>_<id>.m4a` and then its
`.json` manifest into `~/.local/share/oido/inbox/<device>/`; `oido` reads that folder with
`[inbox] enabled = true`. Chunks wait in `Application Support/Oido/spool` until the daemon has them.
`LiveOidoRelayTests` runs a recording through the capture pipeline and the real relay; its header
lists the environment it needs.

On iPhone and iPad the ear beside Settings, at the foot of the sessions list, turns Oído on or off
with a tap; touch and hold for its state, what's waiting to send and its settings. It stays on until
you turn it off, also across launches.

Oído and dictation share one microphone (`Microphone`: one `AVAudioEngine` whose input feeds every
listener), so dictating while Oído listens leaves Oído running and the dictated speech also lands in
its chunks. `AppAudioSession` is the only code that configures or activates the iOS audio session:
Oído, dictation and reading aloud say what they use it for (`AudioSessionUses`), and the session
switches off only when the last of them is done. While Oído is on, other apps' audio keeps playing
at full volume (no ducking for a take). A call, Siri, the keyboard's dictation or another app taking
the microphone ends the current stream (what was heard is queued) and Oído shows it is paused;
`MicrophoneRecovery` brings it back when the interruption ends (with or without `shouldResume`),
retries after 1, 2, 4… up to 30 s while the microphone is still busy, and tries again on new
hardware (AirPods) and whenever the app comes back to the front. The relay connection, which
otherwise closes with the app in the background, stays open while Oído is on (the `oido-listening`
hold), so chunks recorded with the phone locked go as they are made; any that couldn't be sent wait
in the spool and go when the connection is back.

**Conversation mode** (Settings › Oído, or the Oído panel) is for calls and meetings: chunks go at
each pause instead of every few minutes (`OidoConversationTiming`: after 2 s of quiet; past 10 s of
speech, at the next 0.5 s pause; at 30 s when nobody pauses, the next chunk then repeating the last
5 s; an answer under 1.5 s waits to join what follows, or goes alone after 5 s). Its manifests add
`mode: "conversation"`, `overlap_s` and `previous_chunk_id` (after a forced cut) and `speaker`; the
server transcribes them first, with the device's previous words as context, and drops what an
overlap repeats. On the Mac, **Call Audio** also captures what the Mac plays (`SystemAudioTap`, a
Core Audio process tap leaving Happier out; macOS asks once for system audio recording) as a second
pipeline labeled "Ellos", the microphone's being "Tú".

The right panel (iPad and Mac) switches between Tasks and **Oído**: every device that sent speech in
the last day, the chosen one's transcript from the last 20 minutes, and this device's conversation
mode. It reads `<data_dir>/live/feed.json` (`OidoLiveFeed`), which the `oido` server rewrites after
each chunk, through the daemon's `readFile` RPC: every 2 s while the panel or the picker shows,
every 30 s while a conversation is open. **Listen with Oído** (the panel, or a conversation's ⓘ menu)
writes `<data_dir>/bindings/<sessionId>.json` (`OidoSessionBinding`) on that Mac; the server then
sends the session what the device heard every 90 s with `happier session send`, for its agent to
give feedback on, and a bar above the composer shows it listens. Each panel keeps its controls inside
it (Tasks: search, filter, "…" with Select, new task), apart from the conversation's in the window's
bar, where the panel's own button sits alone.

## Dictation keyboard (iPhone, iPad)

`HappierKeyboard` is a keyboard extension for talking into any app's text field, three low floors
high (`KeyboardView`). While the field has nothing of the keyboard's, its main keys are **Dictate**,
which types your words as Whisper hears them, and **AI**, which writes a message from what you tell it.
Once there's text, only the AI goes on: tell it what to change, or tap Fix It (makes a message of
whatever was said, however it came out), Polish (only the mistakes: your words stay), Simpler, Shorter or
In English, as many times as you want, and undo goes back a version. The keyboard never sends on its own:
that's the app's own key, or the field's (send, search…). Tapped with words still on their way, the
field's key is Done and then itself: it's pressed once they're in, and not at all if they didn't make it
(`KeyboardReturnWhenDone`). Delete calls it off.

Delete takes a letter; held, a word at a time, faster and faster. Holding space turns the keyboard into
a trackpad that moves the cursor sideways and up or down (`KeyboardCursor`; a keyboard can't see the
field's layout, so lines in a long paragraph are estimated from the screen width). The globe shows only
where the system doesn't draw one. Add it in Settings › General › Keyboard › Keyboards and turn on
**Allow Full Access** (the App Group, where the app leaves what it hears, needs it).

The keys are drawn as glass (`KeyboardGlass.swift`): neutral grays, one blue, the light on the edge. The
dots are the Happier mark's: they move with the voice (`DictationKeyboard.Channel.publish(level:)`, a
column every 80 ms), measured against the room and the take's loudest (`VoiceMeter`: an iPhone hands over
a much quieter voice than an iPad), and a light crosses them while a Mac writes.

A keyboard can't use the microphone or hold a Whisper model, so the app does the listening. The
first tap opens Happier (`happier-native://keyboard-dictation`), which only turns the microphone on
(`AudioUse.standby`, mixing like Oído) and explains how to go back with the system's ◀, which returns
to the exact app you came from; back there, the keyboard starts the take by itself once the
microphone is on (`KeyboardAutoStart`, within 2 minutes of the tap). The keyboard also asks by command
(`Command.Action.microphone`): on an iPad the link can go to a window that does nothing with it (a
conversation's own). The microphone starts once Happier is in front, its space slid in, and is tried
again if iOS refuses it on the way (`KeyboardMicrophoneStart`); the explanation shows in a window of its
own, over whatever Happier had open (`DictationKeyboardPanelWindow`). The microphone then
stays on in the background for 5 minutes after the last take
(`DictationKeyboardService.standbyDuration`), and Whisper stays loaded meanwhile
(`WhisperRuntime.keepLoadedInBackground`), so later taps start takes without leaving the app in
use. iOS doesn't let an app start recording from the background: when the standby ran out, a call
took the microphone or the app was killed, the next tap opens Happier again. A take ends when the
keyboard closes (another keyboard, another app) or Happier comes to the front; what was heard after
the keyboard closed isn't typed. A take left recording would keep Whisper working and hold the
audio, so reading a message aloud wouldn't start.

What's said to the AI (`TakeKind.ask`) types nothing while you talk: the last of it shows above the
keys. On **Done** the app has a Mac write it (`HappierStore.composeMessage`, `daemon.message.compose` in
[`docs/protocol.md`](../../docs/protocol.md)), trying each one online until one does, and keeps the relay
connection in the background from then until the microphone turns off. `KeyboardDraft` holds the text
the keyboard put in the field: it finds it there, edits made by hand included, puts each new version in
its place, and lets go of it once it's sent, deleted, or the keyboard is in another field. If no Mac
could write, the field stays as it was and the reason shows for a few seconds. Closing the keyboard
meanwhile drops it: on return the field may be another conversation's. Where the field's return key
sends instead of starting a line, a message goes on one line. The AI can't see the conversation: iOS
shows a keyboard only the text of the field it types in.

The two sides talk through `HappierKit/Keyboard/DictationKeyboard.swift`: the app writes
`status.json` and the keyboard `command.json` in the App Group's `DictationKeyboard/` folder, each
followed by a Darwin notification. `KeyboardTyping` decides which takes the keyboard types (each
once, across keyboard reloads, without the period Whisper closes every take with) and
`KeyboardTextSync` turns each revision into deletes and inserts. Deleting, the trackpad, or any edit
that leaves the field no longer ending with what the take typed ends the take: nothing more of it
is typed into the user's fix. A field that empties under the typed words was sent: the take goes
on, and only what is said after them is typed into the next message.

## Passkeys in the iOS browser

The integrated browser uses WebKit's WebAuthn implementation and the system credential picker.
Passkeys stay in Apple Passwords or the user's credential provider. Happier does not implement
a JavaScript credential bridge or store private keys. Authentication requires the user to show
the tab and complete the system prompt.

**Status: Apple declined the Default Web Browser request for `com.devmanny.happier` (Capability Requests, seen 27 Nov 2026), so iOS passkeys and site-matched password AutoFill are unavailable in this browser.** The separate Web Browser Public Key Credential request Apple offers covers macOS browsers only; see [Passkeys in the macOS browser](#passkeys-in-the-macos-browser).
The ordinary `project.yml` does not request restricted browser capabilities. To use passkeys for
third-party sites such as Google, GitHub and Vercel in `WKWebView`, first obtain Apple's
`com.apple.developer.web-browser` managed entitlement for `com.devmanny.happier`:

1. Review [Apple's browser requirements](https://developer.apple.com/documentation/xcode/preparing-your-app-to-be-the-default-browser)
   and submit the [default browser entitlement request](https://developer.apple.com/contact/request/default-browser-entitlement/).
   Apple decides whether Happier qualifies; generating this project does not grant access.
2. Once granted, enable the capability for the App ID and refresh the development/distribution
   provisioning profiles. The profile and the app's signature must both contain the entitlement.
3. Generate the optional iOS project and build with that approved signing configuration:

   ```sh
   cd apps/apple
   xcodegen generate --spec project.browser-ios.yml
   open Happier.xcodeproj
   ```

This variant registers HTTP/HTTPS links and opens the browser on launch, including before
Happier sign-in. Incoming websites open in user-owned tabs. Existing native session, inbox,
new-session and share URLs retain their destinations.

Mac and iPad use a Safari-style native toolbar: the blue Happier mark on the left, back/forward
controls, a centered address field, Share and New Tab, with the tab strip below. The toolbar
reserves the system window controls rather than drawing the mark over them. Browser builds
open a separate browser window when the device supports multiple windows; iPhone uses a sheet.
On iPhone the sheet has Safari's bottom bar: back, forward (only while there is a page to go
forward to), the address pill, the tab count and a menu (Share, Copy Link, Find on Page, New Tab,
Close Tab). A link that opens a new tab (`target=_blank`, `window.open`) shows that tab when the user
tapped it on the page on screen, a session's tab included; one an agent opens, or one from a tab
behind, opens behind it. The tab count rolls when a tab opens. Typing an address leaves only the
pill and **Cancel**. The tab count opens a tab overview with a picture of each page, the user's tabs
first and each session's tabs under its name. Pull down on a page to reload it.
While an address is typed, pages from the browsing history that match it appear above the iPhone bar
(below the address field on iPad and Mac). Only the user's own tabs are recorded, never agents'; the
history stays on the device, forgets pages not visited for a year, and **Clear Browsing Data** in
Settings erases it.

Apple ignores a browser app's Universal Link claims, so this variant omits the app's associated
domains. A session's HTTPS link opens its landing page in the chosen browser; **Open in Happier Native**
uses the existing `happier-native://session/...` URL. Happier's browser variant also renders that
landing page for an incoming HTTPS link; opening the session natively requires that explicit
action. The ordinary app retains direct session Universal Links. The usual relay-switch
confirmation still applies.
The browser variant hides **Open in Default Browser**, which could otherwise reopen the same app.

Run `xcodegen generate --spec project.yml` to return to the ordinary iOS/macOS project. This
spec covers iOS/iPadOS. The [macOS browser variant](#passkeys-in-the-macos-browser) requires its separate
[`com.apple.developer.web-browser.public-key-credential`](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.web-browser.public-key-credential)
approval and is not enabled by the iOS spec.

### Apple entitlement request

Use the signing identity from `project.yml`: display name **Happier**
(**Happier Native** in App Store Connect), bundle ID
`com.devmanny.happier`, development team `DPF7ZLTLN2`. Confirm the same team is selected
in Apple Developer before submitting. Request `com.apple.developer.web-browser`;
the separate app-installation entitlement is not needed for this passkey work.

Apple confirmed receipt on **2026-11-01**, request ID **QHLPSLWXM8**. Receipt does not
grant the entitlement. Wait for Apple's decision before updating provisioning.

Request rationale (summary of the submitted explanation):

> We are preparing an iOS/iPadOS browser configuration for our native Happier client,
> a companion for coding-agent sessions. Its integrated, tabbed browser uses the
> system WKWebView to let people browse websites and authenticate to developer
> services such as Google, GitHub and Vercel. The browser configuration presents an
> address field on launch, including before Happier sign-in, and registers HTTP and
> HTTPS URLs. We request the default-browser entitlement to support this browser
> configuration and WebKit's native WebAuthn flows for third-party websites.
> Credential selection and verification stay in the system interface; Happier does
> not implement a JavaScript passkey bridge or store passkey private keys. This
> configuration still requires validation on a signed, entitled physical device.

The submitted request identifies the existing app as an internal TestFlight build and
clarifies that the browser-entitled configuration is not yet distributed. It does not
claim App Store availability or successful passkey authentication on a physical device.

### Validation

Validation commands:

```sh
python3 -m unittest discover -s tests -v
(cd HappierKit && swift test --filter 'AppLinkTests|SessionLinkTests|DeviceBrowser')
```

Before claiming passkey support, test the **signed, entitled build on a physical device** with
a configured passkey provider. Open each of Google, GitHub and Vercel in a visible browser tab;
select an existing passkey, complete Face ID/device verification, and verify successful sign-in
and session persistence after relaunch. Also cancel the prompt, retry, and exercise a site's
alternative sign-in method. Test session landing links from Safari and native widget links,
with Happier selected and unselected as the default browser. Host tests and a simulator build
do not prove that Apple grants access or that the sites accept authentication.

References: [WebKit's entitlement restriction](https://bugs.webkit.org/show_bug.cgi?id=250912),
[Apple's passkey support for browsers](https://developer.apple.com/documentation/authenticationservices/passkey-use-in-web-browsers).

## Passkeys in the macOS browser

**Status: optional development configuration prepared; the Mac entitlement request was submitted on
2026-11-27 (request ID DVV8996A4C).** Apple approval, provisioning and signed passkey validation remain pending. The iOS request
`QHLPSLWXM8` does not grant the macOS capability.

`project.browser-macos.yml` opens the existing browser window on launch, including before
Happier sign-in. Its address field, tabs and window resizing are available immediately.
It registers HTTP/HTTPS handlers and retains `happier-native` links. Incoming HTTPS session
links render their landing page; the page's explicit action opens the native session.

An Account Holder on the organization team must submit Apple's
[macOS browser passkey request](https://developer.apple.com/contact/request/macos-browsers-passkeys/)
for bundle ID `com.devmanny.happier`, team `DPF7ZLTLN2`. Once Apple grants
[`com.apple.developer.web-browser.public-key-credential`](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.web-browser.public-key-credential),
enable the capability for that App ID and refresh the signing profiles. Then generate the
Mac browser project and use the approved signing configuration:

```sh
cd apps/apple
xcodegen generate --spec project.browser-macos.yml
open Happier.xcodeproj
```

The browser build derives its signing entitlements from `Happier/Resources/Happier-macOS.entitlements`
and adds only the managed passkey capability. The generated file lives in Xcode's derived-files
directory; the ordinary Mac permissions, including push, app groups and associated domains,
remain intact. Generate `project.yml` again to restore the ordinary iOS/macOS project.

For compilation and browser-UI checks before approval, use an unsigned development build:

```sh
xcodebuild -project Happier.xcodeproj -scheme Happier -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO build
```

The configuration tests in `tests/test_browser_project.py` check both optional variants and
execute the Mac entitlement-generation step. Compilation or an unsigned UI check does not
validate access to passkeys. Before claiming support, test **both creation and sign-in with an
existing iCloud Keychain passkey** in the approved, signed Mac build. Check cancellation and
retry, persistence after relaunch, external HTTP/HTTPS links, and native session links. WebKit
and the system credential interface handle these flows; no JavaScript credential bridge is needed.

## Import cookies from Safari

**Development implementation; signed Safari extension validation is still pending.**

The app embeds **Happier Import**, a Safari web extension for Mac, iPhone and iPad.
Enable it in Safari Extensions, open the website in Safari, choose **Prepare Import**,
and grant access to that website. **Review in Happier** opens a local review; the same
review is available in **Settings → Browser → Import from Safari**. Importing requires
an explicit confirmation showing the website and cookie count. The extension reads
only cookies that apply to the current page, including HttpOnly cookies exposed by Safari.
It resolves the cookie store belonging to that tab, rather than falling back to another profile.
It does not read Safari profiles from disk or export passwords, history or bookmarks.

Cookies can grant signed-in access to agents already allowed to use Happier's browser.
They do not guarantee a signed-in session: websites may require other storage, a new
verification or device-bound credentials. Partitioned cookies and cookies whose SameSite
policy cannot be preserved are skipped: WebKit normalizes unspecified SameSite to none,
and SameSite=None requires Secure. The import never weakens those restrictions.

The extension sends its payload through Safari native messaging to its containing app
extension, which writes a protected App Group file. The import does not put cookie values in
links, UserDefaults, logs or the relay. The handoff link carries only a UUID. The files have
owner-only permissions, are excluded from backup, use complete file protection on iOS,
and expire after 10 minutes. Accepting or dismissing the review deletes the handoff;
app launch and inbox access remove expired files. The app writes accepted cookies to
its existing WKHTTPCookieStore, preserving domain/host-only scope, path, expiry,
Secure, HttpOnly and SameSite attributes. Ordinary app launches still open chats.

Development checks (from the repository root, through `hstack-exec`):

```sh
swift test --package-path apps/apple/HappierKit --filter 'SafariCookieImportTests|AppLinkTests'
node --test apps/apple/tests/safari-cookie-export.test.mjs
```

Signed-device validation remains required: enable the embedded extension in Safari,
use a disposable test website/account, allow only that site, prepare and cancel one
import, then accept another and verify the browser cookie store and site behavior.
Repeat with permission denied, an expired handoff, a different Safari profile and a
partitioned cookie. Verify cookies remain local and no values appear in the deep link.
Unsigned compilation and synthetic-cookie tests do not prove Safari extension activation,
App Group provisioning, profile selection or successful sign-in on a real website.

References: [Safari extension permissions](https://developer.apple.com/documentation/safariservices/managing-safari-web-extension-permissions),
[native messaging](https://developer.apple.com/documentation/safariservices/messaging-between-the-app-and-javascript-in-a-safari-web-extension).

## Connect a computer

`happier auth login` on a computer shows a QR (`happier://terminal?key=…&server=…&pairingSecret=…`)
and prints a web link (`https://…/terminal/connect#…`). The supported way to approve it here is
**Settings › Machines › Connect Computer**: it scans the QR (iPhone, iPad) or takes the pasted link
(any device, either kind); Link New Device hands a computer's code there too. Connect does what the
web app's terminal connect does (`TerminalConnect` in HappierKit): it checks this device's key with
the relay, reads `GET /v1/auth/request/status`, and posts the sealed answer (`POST /v1/auth/response`),
V3 (authenticated with the link's pairing secret) when the link carries one. A link on another relay
switches to it, as the web app does; with no sign-in there, the sign-in screen opens on that relay,
the link waits (through a relaunch, for ten minutes or until it expires) and the confirmation comes
back after it. Signing in to a different relay meanwhile moves the waiting link to that relay, as the
web app's `retargetPendingTerminalConnectToServerUrl` does.

**Neither link the CLI prints opens this app from outside it** in the standard build: the app
registers only the `happier-native` scheme (`happier://` belongs to the Expo app), and
`apple-app-site-association` gives this app only `/native/*`, so `/terminal/connect` opens the Expo
app or the browser. Only the browser builds (`project.browser-*.yml`, Happier as the default browser)
receive the web link, and `happier-native://terminal?…` (which the CLI doesn't print) opens the
confirmation directly. Opening the CLI's links here needs one of two decisions outside this app:
register `happier` (it collides with the Expo app), or give `/terminal/connect` to
`DPF7ZLTLN2.com.devmanny.happier` in `apple-app-site-association` (the fragment carries the key).

## Remote screen

See and control a Mac from Happier on an iPhone, iPad or another Mac (plan:
`planes/pantalla-remota.md`, Phase 1). Open it from a Mac's page in Settings › Machines
(**View Screen**) or from a conversation's ⓘ menu (**View Mac's Screen**); it fills the screen on
an iPhone, goes beside the conversation on an iPad and gets its own window on a Mac. On the Mac being viewed, Settings › Remote Screen
› **Allow Viewing and Controlling This Mac** registers the helper.

**How it connects.** The viewer asks the Mac over the relay with three machine RPCs,
`<machineId>:device.screen.v1.{status,connect,disconnect}`, sealed with the machine key like the
daemon's own (`HappierKit/RemoteScreen/RemoteScreenRPC.swift`). `connect` carries a complete
WebRTC offer (one round, no trickle: each side gathers for up to 2 s) plus a timestamp and nonce
that the Mac checks (±60 s, nonces remembered 5 min). The answer comes back the same way, and from
then on the picture (H.264, preferred on both ends) and the input travel directly between the two
devices: the `control` channel (ordered: keys, clicks, text, clipboard, `welcome`/`bye`) and the
`puntero` channel (unordered, no retransmits: pointer moves at up to 120 a second, scrolls).
There is no STUN or TURN yet: both devices must be on the same network or on Tailscale, or the
viewer says it can't reach the Mac directly. Only one device views a Mac at a time; a new one
displaces the old.

**Happier Screen** (`HappierScreenHost/`, bundle id `com.devmanny.happier.screenhost`) lives in
`Happier.app/Contents/Helpers` and runs as the user's LaunchAgent
(`Contents/Library/LaunchAgents/com.devmanny.happier.screenhost.plist` inside the helper itself,
`KeepAlive`). The helper registers that agent with `SMAppService.agent`, not the app: macOS refuses
an unsandboxed program from a sandboxed app ("SMAppService target executable must be sandboxed
because the app is sandboxed"). Settings › Remote Screen writes `RemoteScreen/agent-request.json`
(enable, disable or check) in the App Group and opens a new instance of the helper; an instance
launchd didn't start as the agent (its `XPC_SERVICE_NAME` isn't the agent's label) applies the
request, writes `RemoteScreen/agent-state.json` with the agent's status and any error, and quits.
It is outside the sandbox (it captures the screen with
ScreenCaptureKit and posts HID-level `CGEvent`s) with the hardened runtime. It adds no secret of its
own: it reads the CLI's `~/.happier/settings.json` and `servers/<id>/access.key` at runtime, never
logs them, and says plainly in its log when `access.key` has a shape it doesn't know. While someone
watches it shows in the menu bar (with **Disconnect**), keeps the display awake, and bridges text
clipboards; when the viewer goes, however it goes, it releases every key and button the viewer left
held. Log: `~/Library/Logs/Happier/screen-host.log`. Its state for the app's settings (it can't be
asked directly from the sandbox) is `RemoteScreen/host-status.json` in the App Group;
`Happier Screen --self-test` prints the same without connecting or printing secrets.

**Permissions.** Screen & System Audio Recording (to see) and Accessibility (to control) belong to
Happier Screen, not to Happier. Without Accessibility the viewer only watches. macOS applies a
Screen Recording grant only to a new process, so the helper exits and launchd starts it again when it is
still missing and either the app asks it to check (a distributed notification, sent when the app
comes back to the front with Settings › Remote Screen open, or from **Check Again**) or a viewer
tries to connect (at most once a minute). Accessibility applies to the running
process. On macOS 27 Happier Screen may not be listed: click +, press ⌘⇧G, paste the helper's path
(Settings › Remote Screen › Copy Path), choose it, then scroll the sheet that opens and allow all
five items before clicking Allow.

**Agents using the Mac.** With **Let Agents Use This Mac** on (Settings › Remote Screen, off by default;
`ComputerControlSwitch`, a file in the App Group), Happier Screen also does what this Mac's agents ask through
`device.computer.v1`: `HappierScreenHost/ComputerControl/ComputerController.swift`, one thing at a time. An agent
reads a window as text (`ComputerOutline`: a line and a ref per element, from the Accessibility tree) and acts on
those refs, never on coordinates:

- Pressing a control, choosing a menu item, writing in a native field and plain keys work with the app behind the
  others. What needs it in front brings it there: any click in apps made with Chromium (Slack, Spark), which
  accept a press and do nothing, and writing in web pages, which only take a paste. ⌘ shortcuts are refused for an
  app that is behind, because it ignores them in silence.
- A real click is only made if what's under the pointer is that element; the pointer then goes back.
- After writing it reads the field again and says `not_verified` if the text isn't there, instead of writing twice.
- It never writes in a password field nor shows what one has.

While a session uses the Mac, and for 30 s after, the menu bar says which one, and **Stop Agents on This Mac**
turns the switch off. The log has what was done and in which app, never what was written. To try it on real apps
without the relay, a Debug copy signed for distribution (macOS ties the permissions to that signature) opened with
`--computer-harness <folder>` answers the requests left in that folder (`ComputerHarness`).

**Its displays.** A monitor asleep after a while without use isn't in macOS's list, so a viewer arriving wakes it
and waits up to 8 seconds for it (`ScreenHostService.wakeDisplays`). While they watch, the picture follows the
displays as they change (`displaysChanged`): the stand-in macOS may show while a monitor comes on gives way to
it, and one that's unplugged, to the main one.

**The viewer.** iPad defaults to touch (tap where you click, hold for a right click, hold and move
to drag, pinch to zoom and then one finger pans), iPhone to trackpad (one finger moves the pointer,
tap clicks there); two fingers scroll in both, and Settings › Remote Screen changes the default. Dragging
two fingers always opens or closes them a little, so whichever they do most decides between scrolling and
zooming, until they're lifted (`RemoteScreenTwoFingers`). In touch mode what's under the fingers scrolls; in
trackpad mode, the window in use, wherever the pointer was left (`InputInjector.scroll`, `inFocus`).
An iPad's trackpad or mouse acts where it points, and its keyboard sends Mac key codes (positions,
not characters, so the Mac's layout decides what a key types). The bar under the picture has sticky
⌘ ⌥ ⌃ ⇧ (tap: next key; tap twice: locked), Esc, Tab, arrows, the touch keyboard, **Paste to Mac**
(this device's clipboard onto the Mac's, then ⌘V) and the shortcuts the system keeps (⌘⇥, ⌘Space,
Mission Control, Lock Screen). Text copied on the Mac arrives on this device's clipboard. Face ID
(or the passcode) is asked before connecting, by default on iPhone and iPad.

**Resolution.** **Aa** in the bar gives the Mac's display another of the sizes it can take, for bigger letters or
more room: one that suits this device, and the rest (`RemoteScreenSizeMenu`). The Mac's own monitor shows it too.
It gets its own size back when the viewer leaves or another takes over, and macOS undoes it by itself if Happier
Screen dies (`HostDisplays.resize`, a change for that process only). A Mac whose display has a single size, as one
without a monitor may, has no **Aa**: that needs a virtual display, which macOS has no public way to make.

**To the chat and back.** On iPhone and iPad the Mac belongs to `RemoteScreenCenter`, not to the
conversation it was opened from: turning a large iPhone lays the whole app out again (`MainView.layout`),
and that used to close it. It is drawn in a window of its own over the app: the whole screen, or a small
live window in a corner while you're in the chat (touch it to go back, drag it to another corner, ✕ to
disconnect). On an iPad wide enough it is a panel beside the conversation (`RemoteScreenBeside`) with a
handle to share the width; the sessions' sidebar and the Tasks panel fold away when they don't fit. Out of
sight it stays connected while the app is being used and rests after 30 seconds without a touch or a key,
or with another app in front (`RemoteScreenStay`); going back to it connects again. Face ID is asked once
while the app stays in front, and again after more than 30 seconds away. The picture is drawn only in what
the bars and the touch keyboard leave free (`KeyboardCover`): it is centred, zoomed and moved there, and a
zoomed picture keeps its size when that area changes. On a phone on its side the keys show on demand (⌘).

**WebRTC.** `HappierScreenKit` links stasel/WebRTC 158.0.0 as a local binary target
(`HappierScreenKit/Vendor/WebRTC.xcframework`, ignored by git). SwiftPM's own download of the
remote binary hangs on a keychain prompt for github.com, so `HappierScreenKit/fetch-webrtc.sh`
fetches it with curl and checks the SHA-256 that release publishes; it does nothing when that
version is already there, and `HAPPIER_WEBRTC_ZIP=/path/to.zip` uses a local copy. `project.yml`
runs it as XcodeGen's `preGenCommand`, so `xcodegen generate` (and the release scripts that run it)
fetch it first; run it yourself before `swift test` in `HappierScreenKit`. WebRTC is kept out of
HappierKit because the widgets, keyboard and watch link HappierKit. WebRTC 158 announces H.264 at
level 3.1 on Apple platforms, and at that level the encoder silently sends nothing at 3440×1440, so
both codec factories announce level 5.2 (frames up to 4096×2304; the helper captures larger
displays scaled down to that width).

```sh
(cd HappierScreenKit && ./fetch-webrtc.sh && swift test)   # loopback: both ends over real WebRTC
```

## Moving a session to another machine

A conversation's ⓘ menu offers **Move to Another Machine…**, and its computer's menu each machine by name
(it only opens the same sheet with that one chosen), for Claude and OpenCode sessions when the
relay turns `sessions.handoff` on. It is the official app's handoff: the session keeps its id, and the
machine it is on coordinates the move (`daemon.sessionHandoff.start`), so the app only asks once and
then looks at that operation (`actionOperation.*.v1`). Closing the app or losing the relay doesn't
stop it. While it moves, the conversation shows how far it is and messages stay in the composer.

The project's files go too unless the folder is already on the other machine; a folder that is there
is never written to (the copy goes beside it). A Git project takes its history and uncommitted
changes, plus its `.env` files if asked; other ignored files stay. A linked worktree arrives without
its history, a folder without Git is copied whole, and a home folder is never copied.

## Terminal

A conversation's ⓘ menu opens **Terminal**: a shell on the session's machine, in the session's
folder. It covers the screen on iPhone and iPad and gets its own window on a Mac. The shell is the
daemon's (`daemon.terminal.*`, `packages/protocol/src/daemonTerminal.ts`) under the key
`session:<id>:terminal`, the one `apps/ui` opens for the same session: both show the same shell,
and closing the screen leaves it running (the daemon ends the ones nobody used for a while).

`HappierKit/Terminal/MachineTerminal.swift` asks for the shell, reads what it prints by cursor at
the web client's pace and sends what is typed in order; `SessionTerminalView.swift` draws it with
SwiftTerm. The shell follows the screen's size. A daemon from before its PTY relays took resizes
(`apps/cli/src/integrations/pty/relayPtyProcess.ts`) answers `terminal_resize_unavailable`: the
screen then says the shell keeps the width it started with and offers to restart it to fit. Under
launchd those daemons also start the shell without `TERM`, so prompts that ask for 256 colors come
out uncolored there.

```sh
(cd HappierKit && swift test --filter 'MachineTerminalTests|aSessionsTerminalIsAShellOnItsMachineInItsFolder')
```

## Protocol mapping

Each Swift module follows the TypeScript owner it mirrors; check that owner when the protocol changes.

| Swift | Canonical owner |
| --- | --- |
| `Crypto/*` | `packages/protocol/src/crypto`, `apps/ui/sources/encryption`, `docs/encryption.md` (golden vectors in tests) |
| `Auth/*` | `apps/ui/sources/auth/flows`, `buildAccountLinkResponse.ts`, `secretKeyBackup.ts` |
| `Realtime/*` | Socket.IO v4 at `/v1/updates` (`docs/protocol.md`) |
| `Transcript/*` | `apps/ui/sources/sync/typesRaw/normalize.ts`, `apps/ui/sources/sync/reducer/**` |
| `Sync/HappierStore` | `apps/ui/sources/sync/**` (sessions v2 list, messages paging, pending queue v2, session RPC) |
| `Sync/PermissionReply` | `PermissionFooter.tsx`, `apps/cli/src/agent/permissions/**` |
| `Push/*` | `apps/cli/src/api/pushNotifications.ts`, `apps/ui/sources/activity/notifications/notificationRouting.ts` |
| `Terminal/*` | `apps/ui/sources/hooks/machine/useMachineTerminalSession.ts`, `apps/cli/src/api/machine/rpcHandlers.terminal.ts` |

## Push notifications

The CLI sends notifications to the tokens registered at `/v1/push-tokens`. This app registers
`apns:<sandbox|production>:<bundle id>:<device token>`, which the CLI delivers directly through
APNs (`apps/cli/src/api/apnsPush.ts`); Expo tokens from the React Native app still go through Expo.

Each machine that runs sessions needs an APNs auth key of the signing team:

```sh
# ~/.happier/AuthKey.p8 is the key downloaded from developer.apple.com → Keys (APNs enabled)
echo '{"keyId":"<KEY ID>","teamId":"DPF7ZLTLN2","keyPath":"AuthKey.p8"}' > ~/.happier/apns.json
```

Without it the CLI skips `apns:` tokens. Development-signed builds register sandbox tokens;
Developer ID/App Store builds production ones.

## Apple Watch

The watch keeps no account keys and never talks to the relay: the iPhone app is its only source.
`AttentionWidgetPublisher` sends it the same two snapshots the Home Screen widgets read
(`AttentionSnapshot` with the first pending request and the agent's last words, `ActivitySnapshot`)
as the WatchConnectivity application context; the watch app saves them in the App Group for its
complications (Push to Talk, Needs You, Working Now, Usage). The app is one screen: the walkie-talkie's
cards, with Oído's ear in the corner. Approving and answering in writing are left to the iPhone and its
notifications. What the watch asks goes to the iPhone as `WatchMessage`s, answered through
`HappierStore` even when it's woken in the background. WatchConnectivity calls the reply handlers on
its own queue: they must be `@Sendable`, or Swift closes the app (Dec 2026). "New session in Happier" is
an App Shortcut on both the iPhone and the watch (Siri, Shortcuts, the Ultra's Action button), through
`QuickSessionStart` → `createSession` with the agent, model, effort, machine and folder the
new-session screen last used (`NewSessionDefaults`).

**Oído on the wrist.** The ear at the top of the watch app starts and stops a recording
(`WatchEar`). watchOS lets a recording start only with the app in front; it then goes on with the
screen off (`UIBackgroundModes: audio`). The watch has no speech classifier and no relay: it writes
AAC pieces of a minute (`PieceRecorder` with `OidoM4AWriter`), named by `OidoWatchRecording`
(start, and whether it ends the recording), and hands each finished one to the iPhone with
`WCSession.transferFile`, which queues it until the phone is reachable; a piece leaves the watch when
its transfer finishes, and one still there goes again when the app is next in front. The iPhone
(`WatchBridge` → `OidoController.takeWatchRecordings`, from `Application Support/Oido/watch`) runs
each piece through its own speech gate (`OidoPipeline.ingest`) under `device_id` `reloj` and source
`happier-watchos`, whether or not Oído listens on the phone, and the uploader sends those chunks with
its own. A piece delivered with the app in the background doesn't wait for the app to be opened: it
holds the relay connection (`HappierStore.holdConnectionInBackground`, named holds shared with auto
read) and the background time iOS grants until the spool is empty. A piece it can't read goes to
`rejected/`. A call or Siri pauses the recording, with a tap on the wrist; it
starts again when the app is back in front. "Oído" (`ToggleOidoIntent`) is also an App Shortcut on
the watch for the Ultra's Action button (Settings › Action Button › Shortcut), Siri and Shortcuts: it
opens the app (a recording can't start from the background), listens or stops, and taps the wrist.

**Walkie-talkie.** The watch shows one conversation (`WatchCards`, `WalkieView`), which the crown and the
finger scroll. Its name, a glass button on top, lists the others to pick from: the pinned ones, in the order
of the iPhone's Pinned section, and then the most recent, 15 in all without the ones another started. They
keep their place from when the list is opened until the app is next opened. The screen goes past the
system's margins to the edge, with the buttons following the corners, and the one on screen hears you. The receiver is an account setting (`nativeWalkieSessionV1`), so any
device can change it: also **Receive Walkie-Talkie** in a conversation's ⓘ menu or its context menu in
the list, where a small watch marks it. The iPhone leaves the watch the receiver and the list
(`WalkieContext`, in the application context; a new receiver goes at once, not at the widgets' pace). A
choice made on the watch goes back as `WatchMessage.walkieTarget`, or with `transferUserInfo` while the
phone is out of reach.

A card shows what you said last, in blue, and what the agent answered. While it's on screen the watch
asks the iPhone for the last messages (`WatchMessage.words` → `HappierStore.walkieWords`, read without
opening the conversation, with yours still waiting for the agent), every 25 s, or every 5 s while the
agent works, owes an answer or is being read. `WalkieWords.main` picks the answer since your last message,
skipping the short asides after it ("nothing else found"), and the card opens there (`anchorId`). The crown or the finger
moves inside the conversation, never to another one: down to the rest of a long answer, up to older messages,
which load on the way (`WatchMessage.olderWords`). Touching one reads it aloud, and holding it also reads what the
agent said after it (`WalkieWords.recap`), unless the speaker is crossed out.

What arrives is read aloud in order (`WalkieHeard`): the speaker has a blue ring while that's on, and touching
it crosses it out and silences the watch until it's touched again (which reads what's on screen). Closing the
app silences it at once too, and it doesn't start by itself when it's opened again; with the wrist down
(`isLuminanceReduced`) it goes on. watchOS freezes an app soon after the screen dims and lets it go on sounding only
through headphones (the speaker, just from the Series 10 and the Ultra 2 on), so while it reads the app holds an
extended session (`WatchAwake`, `WKBackgroundModes`: an hour at most, over when the crown is pressed). It never reads while Oído listens or you talk. The voice is the watch's
own, synthesized ahead into one stream that doesn't stop between messages (`SpeechStream`): with the
system's own queue the app was suspended between sentences with the wrist down and long messages came
out in bursts. A notification's sound or Siri only pauses it, when the sound stops for any other reason it goes on
from that phrase, and a phrase the synthesizer never answers for is left out rather than all that follows. When a
reading is cut short, by you too, the iPhone saves what happened, never what was read, with its reports
(`watchWentQuiet` in `happier diagnostics pull`, with the watch's build); so does the first whole one of each build
(`SpeechTrace`). The stream stays on five minutes after the last word, so what comes next is read with the
wrist down too, if the iPhone still answers; later, the notification taps the wrist, and touching it opens
that card and reads it, unless the speaker is crossed out.

Holding **Talk** records until it's let go; sliding up to the top of the screen first cancels, with the whole
screen in red and a tap on the wrist to say so, and six seconds to undo it. A tap talks hands-free until the next one. The **Push to
Talk** complication (`happier-watch://talk`), control (`TalkControl`: the Ultra's Action button, under Settings
› Action Button, and Control Center) and App Shortcut (`ToggleWalkieIntent`) open the list of conversations, to
choose whom first: nothing is recorded until you hold or tap **Talk** there. Pressed while you talk, they send
what you said (`WatchCards.calledFromOutside`). A tap on the wrist
says the microphone is on. A touch the system takes away (a notification on top) isn't letting go: it goes
on hands-free (`WalkieButton.touchLost`), and while you talk nothing is refreshed, shown or sounded. When a
call or Siri takes the microphone the same recording goes on after it. Oído on the watch lends the
microphone meanwhile.

**Nothing said is lost.** The recording (`WalkieRecording`, one file however long it is) names the
conversation it was said to, so changing the receiver afterwards doesn't reroute it, and stays on the watch
(`WalkieOutbox`) until its message is in that conversation: the watch asks about it with its `words`, and the
relay finds it by its local id, the recording's. After ten minutes without showing up it's sent again by itself, up to three times; after
two, or when the app closed while you talked (it's rebuilt from an uncompressed copy written as you go),
the card says so and offers to send it or delete it. The iPhone puts it in Oído's spool whole, ahead of
everything else and without the speech gate, with `mode` `walkie` and `session_id` in its manifest; the
`oido` server on the Mac transcribes it first, sends the text with `happier session send` and keeps trying for a
week. Every step ignores one it already has. It needs Oído's computer chosen on the iPhone (Settings ›
Oído) and an `oido` server that knows the walkie-talkie; an older one moves these to `rechazados/`.

## Current scope

Sign in by linking from another device (QR) or with the secret key; connect a computer that ran
`happier auth login`; session list; chat with
Markdown, thinking, tool calls, inline permission approval, agent questions, stop and archive;
new sessions on a machine; attachments; dictation, also from any app with the dictation keyboard;
push notifications.
Not yet: live voice conversations, artifacts, file diffs.

**The conversation shows all the agent says and thinks**, while it works and once it's done, with the steps in
between in a small glass capsule each (`WorkRow`, `ChatRow.rows`): a terminal and how many there were, or what the
agent is doing while they run. One touch opens them all, each in words (`ToolRendering.words`: the phrase Claude
writes for every command, or the verb and the file) with an icon for what it does (`ToolRendering.icon`), with how long they took and which failed; one more on a step
shows what it ran and what came back. A thought without its words says nothing and isn't counted. A finished turn folded into one line and its answer was tried for a day and taken back, and so
was folding its thinking: how the agent got there must be in sight. Whoever finds the thinking in the way chooses in
Settings › **Thinking**, or in ⓘ, which is the same picker (`ThinkingPicker`). The choice is the account's
(`AccountSettings.thinkingDisplay`), for every conversation and device: open, a line each that opens, or hidden, which
puts it with the steps around it, where it still opens. Claude Code only hands over its
thinking in words with `"showThinkingSummaries": true` in its `settings.json`; without it, it comes empty.
Thinking is never read aloud. What other sessions report, with the replies that are only for the record (`<fyi>`), is one
capsule too, with how many there were and what failed or needs you (`UpdatesRow`). Until the agent's turn ends they wait in
line under the header, outside the conversation: a capsule each, with what happened by its icon and the session's name,
the next to get in first and the rest by swiping (`QueuedNotices`). Days are separated; the time of each message shows
while dragging the conversation to the left (`MessageTimes`), and on a Mac or with a pointer in the message's
menu. Search, a pinned message or a search result open the line that holds what they're looking for.
A narrow bar (the iPhone, a small iPad window) only has ⓘ: the usage rings come out when a limit reaches 80%
(`SessionToolbarLayout`), and are otherwise in the menu, whose less used entries are under **More**.
The box always shows the model, its effort and the permissions: a box that kept them until you wrote was taken
back too. The agent's pill and the line it's on stay above it. Reading aloud is one line
as well, with what it's saying: touching it brings out the rest, and the message being read has an outline. A
call, Siri or headphones that come and go stop the voice without it ever saying so; it starts again from the word
it had reached (`ReadAloudRecovery`), and what stopped it is saved for `happier diagnostics pull`
(`readAloudStopped`).

With the app minimized, auto read stays awake while the agent works, however long it's silent, and for half an hour
after its turn: it often comes back on its own (a test run, an upload, another session's answer). Then it goes to
sleep, so silence and an open connection don't run for hours, and the Live Activity says it's paused until the app
is opened (`AutoReadIdle`). While Oído listens it doesn't sleep: the app is awake anyway.

While a message of a conversation is read aloud, the sentence being said keeps its light and the rest of the message goes dimmer
(`ReadingLight.swift`; Manny chose it over a marker). It goes by sentences, the same ones the player shows and its
buttons skip, so it doesn't flicker word by word. `SpokenText.marks` finds each one in the text as shown, also where
it's said differently (a link, a code); a table is lit row by row, and code, which isn't read, stays dim. The
conversation follows the voice but moves only when the sentence is out of sight (`ChatScroll.target`). Whoever
scrolls somewhere else is left there until what's read is in sight again, and who was at the end goes back to it when
everything was read (`followReading`).

**The top of the conversation** says which computer it runs on, with the icon picked for it and a light (green while
it's on, none until it's known: `SessionComputer`). Touching it opens that computer's terminal or screen, or the
move to another one. In a narrow bar it's an island with the title and the folder, with no bar behind: what
scrolls under it fades away (`HeaderFade`). A sub-session's opens its parent from there, and a title that was cut
heads its menu whole. The island is
the bar's title (`.principal`), so the bar itself fits it between the buttons: as one more item of its own width,
a long title put every button away in a "…" on the phones with wider margins. It draws its own glass so that the
icon keeps its place whatever margin the system's would add. In a wide window and on the Mac the icon goes beside
the bar's own title.

**The session list** opens with the agents, then the computers in a panel of their own, then the sessions. The
agents need no title: the ring keeps its two arcs (the week gone by, what's used), the name is blue while the
agent works and red when it failed, and the last circle adds an agent; holding one starts a session with it or
edits it. A computer's row has its whole name, in as many lines as it takes, its terminal and its screen; touching
the name opens its page (name, icon, daemon, who can use it, removing it). A session's row has its logo, its title
(bold with something unread), where it works and who works there, and one small icon at most (`SessionRowMark`);
one that started others has a button with how many, which unfolds them beneath. What isn't used every time is in **…**: tasks, putting sessions to
rest, the filter, grouping by folder, new agent, reordering agents and connecting a computer. A section's counts
show while it's folded. The light beside the name is the connection.

**On iPad everything that can be touched reacts to the Apple Pencil or a pointer** held over it, with the
system's highlight, or its lift on glass. `.plain`, `.borderless` and `.glass` buttons and `List` rows don't do
it by themselves, so each one says so with `pointerHover`, `pointerHoverRow`, `pointerHoverListRow` or
`glassHover` (`Design/Components.swift`); a disabled control doesn't react. Message bubbles don't either: they'd
flash while you read with the Pencil in hand.

The session context menu's **New Session in This Folder** opens the normal new-session
assistant with that session's machine and folder. **Move Into… → Group Both in a New Session**
uses the same assistant, including agent, model, effort and permissions; the new parent starts
in the shared folder (or the target's folder across machines). Cancelling leaves both sessions
unchanged, and nesting happens only after the parent has started. In the assistant, hold the
microphone to dictate, release to keep the text for review, or slide to the trash to cancel.
Sending explicitly starts the session.

On Mac and iPad the browser keeps its own window, with tabs above the navigation/address row
and the original blue Happier icon beside the native window controls. Agent activity is a subtle
blue tab outline and pulsing sparkles; the desktop address field stays quiet.

**Settings → Dictation** downloads Whisper models (WhisperKit, Core ML): Large v3 Turbo (~627 MB,
recommended on iPhone), Small (~487 MB), Base (~147 MB) and Tiny (~77 MB), multilingual only and
only those WhisperKit's device table lists for the device. Each downloads once, with progress,
then compiles for the device; they are kept in Application Support and each is deletable. Several
can be kept: the one tapped (else the latest download, else the most accurate left) is in use.
While one is in use and the device can run it,
dictation transcribes on the device in the dictation language (Settings › Dictation › Language;
Automatic takes the device's first language it supports), never auto-detected, with text
appearing about once a second and the rest when you stop (tap or release); silence and short
noises (under 0.3 s) are not transcribed, and the phrases Whisper writes for silence ("Gracias.",
"Gracias por ver el video.") are dropped from a pass with under half a second of speech. Each pass
is decoded on its own, so a word Whisper capitalized only because a pass starts mid-sentence takes
the lowercase it was written in elsewhere in the take; a segment with no word in it ("." for a
breath) is dropped; in Spanish a lone "C." is "Sí." Settings ›
Dictation › Writing Style (`DictationStyle`) sets how every take is written, in the composer and
the keyboard: opening ¿ ¡, capital letters, and periods between sentences (off: commas, no closing
period). By default text is written as dictated. Without a model it uses Apple's SpeechAnalyzer when the language is installed, else
SFSpeechRecognizer. `Dictation` owns the take, on the app's shared microphone (see Oído); `DictationEngine.choose` picks
the device's engine and `DictationEngine.forTake` the take's. A take never waits for Whisper to
load: while the model isn't in memory (it is let go when the app leaves the screen and loads again
when it's back, and on low memory until the next dictation), Apple's engine dictates that take.
When speech recognition is allowed, Apple's engine also takes a take over, with all its audio,
when Whisper fails, is let go mid-take or has no words 3 s into its first pass. Settings →
Dictation → Diagnostics shows the last take (engine and why, time to the first words, Whisper's
passes, voice and room levels, Low Power Mode/heat) and the model's state and last load time.

**Settings → Read Aloud → Languages** limits automatic language detection to the languages
enabled there. The initial selection follows the device's preferred languages; the default
language is used when text has no detectable language. This applies to both single-message
reading and the continuous conversation queue. Voices remain selectable per language, with
samples and a preference for installed Enhanced/Premium voices. The list comes from Apple's
public speech API; availability varies by OS/device, so the app does not assume a particular
Siri voice is available or exclude one the API exposes.

A message's menu reads it alone (**Speak**) or with everything the agent said after it (**Read from
Here**, `ReadAloudQueue.recap`), to catch up. An agent's message whose first line is `<fyi>` is only for the
record, such as taking note of a child session's report: it's shown dimmed, without the mark, and neither
Read from Here, auto read nor the watch reads it unless it's the one chosen (`FYIMark`). The base system
prompt teaches the mark (`HAPPIER_BASE_SYSTEM_PROMPT_FYI_V1`), so sessions started by an older CLI don't use it.

The microphone's ready sound plays
after recording starts, for both tapping and holding in chat and the new-session assistant.
