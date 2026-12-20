# MacMonitorControl: Technical Audit and Engineering Plan

Branch: improve/10x (clean, read-only audit; nothing under the project was modified or committed)
Baseline run for this audit: Apple M4 Pro, macOS 27.2.1, Xcode 27.2, built with
`xcodebuild -project MacMonitorControl.xcodeproj -scheme MacMonitorControl -destination 'platform=macOS' -derivedDataPath /Users/lavlu/.hermes/cache/scratch/mmc-dd test`
Result: `** TEST SUCCEEDED **`, 14 tests, 0 failures (DisplayConnectionTests 5, DisplayLayoutTests 6, DisplayTopologyTests 3).
Built Debug product: arm64 only (thin), ad-hoc signed, TeamIdentifier not set, bundle id `local.macmonitorcontrol.app`.
Assumed minimum deployment target: macOS 14.0 (already set; allows Observation, App Intents, SMAppService, MenuBarExtra).

Scope reminder: UI/UX design is owned by the MacDesigner bot. This document only specifies engineering contracts the UI will consume.

Evidence labels used below:
- [verified-here] I ran it on this machine this session.
- [source] read from a cited upstream source this session.
- [unverified] from general knowledge or not testable here; needs hardware validation.

---------------------------------------------------------------------------------------------------
## 0. Codebase snapshot

1,672 lines total: 6 source files, 1 test file.

- DisplaySystem.swift (243): value types (Display, DisplayMode, DisplayTopology), CoreGraphics enumeration, mode listing, CGDisplayConfiguration helper, pure layout math.
- DisplayConnection.swift (130): SkyLight dlsym wrapper (CGSGetDisplayList, CGSConfigureDisplayEnabled), identity resolution.
- DisplayModel.swift (374): the single ObservableObject. Owns state, preview/keep/revert state machine, aliases, dimming, shortcuts, connection changes, timers. Calls static CG/CGS functions directly.
- DisplayOverlays.swift (78): NSPanel black overlays for dimming and identify notices.
- GlobalDimmingShortcuts.swift (57): Carbon RegisterEventHotKey, fixed ⌃⌥[ and ⌃⌥].
- MacMonitorControlApp.swift (573): MenuBarExtra + all SwiftUI views (not reviewed for design).
- Tests: only pure functions (layout math, identity matching, topology equality) plus 2 tests that read the live WindowServer and skip when there is no display session.

The pure logic is good and well tested. The weak spot is that DisplayModel mixes policy, state, IO and timers, and calls statics, so none of the dangerous behaviour (preview/revert, disconnect, wake handling, dimming lifecycle) can be tested without real displays.

Probe results on this machine [verified-here] (throwaway program in /Users/lavlu/.hermes/cache/scratch/mmc-probe, not in the project; read-only calls):
- SkyLight: CGSConfigureDisplayEnabled present, CGSGetDisplayList present.
- DisplayServices: DisplayServicesGetBrightness, SetBrightness, CanChangeBrightness, RegisterForBrightnessChangeNotifications present; DisplayServicesBrightnessChanged MISSING on macOS 27.2.1.
- CoreDisplay: CoreDisplay_Display_SetUserBrightness, CoreDisplay_DisplayCreateInfoDictionary present. IOKit: IOAVServiceCreateWithService, IOAVServiceWriteI2C, IOAVServiceReadI2C, IOFBGetI2CInterfaceCount, IOI2CSendRequest present (IOFB/I2C symbols exist but Apple silicon does not use that path).
- DisplayServicesGetBrightness on the built-in XDR display (id 1): rc=0, value 0.724. On the external display (id 2): rc=1000 (non-success), so DisplayServices does not drive that external; DDC is the path.
- ioreg: 12 DCPAVServiceProxy matches; one has Location="External" (the DDC candidate), one "Embedded".
- Consequence: "symbol present" is not "feature works", and individual symbols disappear across macOS releases (BrightnessChanged). Every private call needs optional resolution and per-call fallback.

---------------------------------------------------------------------------------------------------
## 1. Code review findings

Priority meaning: P0 = can strand a user, corrupt state, crash/UB, or blocks shipping. P1 = real bug or reliability/perf problem users will hit. P2 = hardening, maintainability, minor.
Line numbers refer to the current branch.

### P0

P0-1. Preview revert can silently abandon a changed display state.
DisplayModel.swift:269-278. `revert()` calls `finishPreview()` (cancels timer, clears `preview`, clears deadline) at line 271 and only then evaluates `guard !previous.isEmpty else { return }` at line 278. If no display can be verified (for example every UUID changed or was ambiguous after the change), the function returns having cleared the preview but never restored anything, never refreshed, never set an error. The user is left in the previewed (possibly unusable) state with no countdown. Same pattern at the `catch` (line 299-301): preview state already gone, only a text error remains.
Fix: keep `preview` alive until restore succeeds; on failure or empty `previous`, fall back to `CGRestorePermanentDisplayConfiguration()` (public CoreGraphics API; previews are applied `.forAppOnly`, so the permanent configuration is exactly the pre-preview state), then refresh and surface the error. Extract the state machine so this is unit-testable (see backlog A3, B1).

P0-2. Private-API binding is unguarded: UB/crash risk on OS change.
DisplayConnection.swift:41-55. Two C function pointers are produced via `dlsym` + `unsafeBitCast` to hand-written `@convention(c)` signatures (`CGSConfigureDisplayEnabled(CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError`). There is no OS-version/build gate, no arch gate, no self-test, no kill switch. If Apple changes an argument type or count, the call corrupts the stack or the display configuration with no Swift-level error. `isAvailable` (line 57) means "the symbols resolved", and the UI (MacMonitorControlApp.swift ~354-360) treats it as "disconnect works". The dlopen handle is also deliberately leaked (fine) but the load is process-global with RTLD_LAZY.
Fix: a single `PrivateAPI` registry that (a) resolves symbols optionally, (b) gates each feature on an allow-list of tested macOS builds ("verified", "untested but allowed", "disabled"), (c) offers a user/defaults kill switch and a remote-able deny list shipped in the app, (d) performs a no-op self-test (for CGS: call CGSGetDisplayList and compare with CGGetOnlineDisplayList before ever calling the mutating function), (e) wraps every call so errors map to typed errors, (f) logs the macOS build + result. See section 2.6 and backlog A5.

P0-3. Not shippable as-is (distribution blockers).
MacMonitorControl.xcodeproj/project.pbxproj: `PRODUCT_BUNDLE_IDENTIFIER = local.macmonitorcontrol.app` (lines ~203/376), `CODE_SIGN_STYLE = Automatic` with no team, no `ENABLE_HARDENED_RUNTIME`, no entitlements file, no `ENABLE_APP_SANDBOX` (so unsandboxed, which is correct for the private-API/DDC goal), built product is ad-hoc signed and arm64-only. The bundle id is also the UserDefaults domain, the SMAppService identity and later the Sparkle identity, so renaming it after users exist orphans their aliases and login item. Decide the final reverse-DNS id now (backlog A1) and migrate. Plan in section 5.

### P1

P1-1. Per-display state keyed by CGDirectDisplayID instead of stable identity.
DisplayModel.swift:12 (`dimming`), 70-72 (filter), 74-80, 9 (`selectedID`). Display IDs are re-assigned across sleep/wake, hot-plug and software disconnect/reconnect. The refresh filter (line 70-72) keeps dimming only when the same ID still maps to the same UUID, so an ID change with an unchanged monitor silently drops the dimming level and removes the overlay. DisplayOverlays.swift:5-7 also keys windows by ID. Aliases are already UUID-keyed (line 18, 149-153), so the model is inconsistent.
Fix: introduce `DisplayIdentity` (section 2.2) and key every persisted or cross-refresh state by it; map identity to the current CGDirectDisplayID only at the backend edge.

P1-2. Refresh storm and main-thread blocking.
DisplayModel.swift:48-55, 61-88, 309-311. `didChangeScreenParametersNotification` fires in bursts during a reconfiguration, and each one runs a full `refresh()` synchronously on the main actor: CGGetOnlineDisplayList, NSScreen, CGDisplayCopyAllDisplayModes (via `reloadModes()` line 69, plus a second time through `selectedID.didSet` at line 66-68), and for disconnected displays the SkyLight list. Mode enumeration can take hundreds of ms on some displays and it ends up on the menu thread. Also `CGCompleteDisplayConfiguration` (DisplaySystem.swift:147) blocks the main thread for the length of a modeset.
Fix: use `CGDisplayRegisterReconfigurationCallback` (begin/end flags, `kCGDisplayBeginConfigurationFlag` means "wait") and coalesce with a 250-400 ms debounce; compute mode lists lazily only for the selected display and cache per identity; move CG calls to a backend actor/serial executor; apply transactions off the main thread and publish results back.

P1-3. Wake race: displays may not be enumerated when `didWakeNotification` arrives.
DisplayModel.swift:52-54. A single refresh runs at wake. Monitors often re-appear 1-5 s later, and DDC will fail if sent too early (Lunar documents "Delay DDC after wake" for the same reason [source: lunar.fyi/faq]). Also no handling of `screensDidWake`, session switch (`sessionDidResignActive`/`BecomeActive`), or system lid-open events.
Fix: wake handler schedules refresh at +0.5 s, +2 s, +5 s (cancellable, coalesced), and gates DDC until a wake-settle delay passes.

P1-4. Software-disconnected displays are tracked only in memory and can become unremovable.
DisplayModel.swift:16, 233, 74-80; DisplayConnection.swift:78-96. If the monitor is physically unplugged/power-cycled while software-disconnected, `registeredDisplays()` may no longer list it; `reconnect` then throws `couldNotLocate` and the entry (line 16 array) has no Forget/Remove path and `refresh()` only removes it when `isConnected` becomes true (line 74-80). Disconnect is applied `.forAppOnly` (DisplayConnection.swift:93), so quitting the app restores it; that is a useful safety net but it is undocumented in the UI and is not a persistent disconnect. Needs explicit semantics: "disconnect lasts while the app runs". Also unknown: behaviour across sleep/wake with the app running [unverified, needs hardware test M-C2].
Fix: add `forget`, add "Reconnect all" fallback (also on `applicationWillTerminate`, explicit), and persist the intent so a relaunched app can show "was disconnected".

P1-5. Silent no-op when busy.
DisplayModel.swift:219 (`changeConnection`), 335 (`startPreview`): `guard preview == nil, !changingConnection else { return }` drops the user action with no feedback or queueing. Convert to a serialized command queue with explicit "busy" result.

P1-6. Confirmation UI is fragile (needs verification, then fix).
The 15 s preview (DisplayModel.swift:355-360) is only surfaced inside the MenuBarExtra `.window` popover (MacMonitorControlApp.swift:40, 410-431). A modeset flicker or any click elsewhere typically dismisses a `.window`-style MenuBarExtra, so the user can't reach Keep and always gets auto-revert [unverified; verify on hardware]. Engineering ask: expose the confirmation as model state that does not depend on the popover being open, plus a hotkey-able Keep/Revert and a recovery hotkey (Escape-to-revert). Presentation is for MacDesigner.

P1-7. No logging, no diagnostics.
There is no `os.Logger` anywhere. Display/DDC bugs are only diagnosable from logs plus an anonymized topology dump. Error handling is a single `@Published var error: String?` (DisplayModel.swift:14) that is overwritten, so concurrent failures lose information, and CG error codes are only shown as raw numbers (DisplaySystem.swift:164).
Fix: `os.Logger` per subsystem with privacy markers (serials/UUIDs `.private` or hashed), structured `AppError` with category + remediation, a diagnostics export (macOS build, Mac model, per-display identity hash, connection type, capability results) with serials redacted, matching the report's recommendation.

P1-8. Hotplug identity is weaker than the code assumes.
DisplayConnection.swift:27-38 and DisplaySystem.swift:106-109. Identity = CG UUID, falling back to EDID vendor/model/serial. On Apple silicon `CGDisplaySerialNumber` is frequently 0 [unverified], so the fallback only helps for some monitors; two identical monitors without serials share EDID-derived UUID and are correctly treated as ambiguous (good), but then nothing can be saved for them. For presets and DDC you need a richer identity (EDID UUID, alphanumeric serial, IO display location/port path, product name, transport) like m1ddc's selector set [source: m1ddc README] and MonitorControl's scoring [source: Arm64DDC.swift]. See section 2.2.

P1-9. Dimming has a hidden fixed semantic and no persistence or lifecycle contract.
DisplayModel.swift:41 (`dimmingLimit = 0.75`) duplicates the slider range in the view (MacMonitorControlApp.swift ~268). Dimming is not persisted, not restored after relaunch/wake with new IDs (P1-1), and not cleared on `applicationWillTerminate` (a crash removes the overlay, which is a good fail-safe; a hang does not). Overlay windows at `.mainMenu` level (DisplayOverlays.swift:16) may or may not cover the menu bar consistently (equal level to the menu bar) and are visible to screenshots/recording (default `sharingType`) [unverified; test M-B3].

P1-10. Test suite cannot protect the risky code.
Tests/.../DisplayLayoutTests.swift: no test exists for the preview/keep/revert flow, alias persistence, dimming clamp/limit, connection state machine, hotkey registration, or any timer. Two tests read live WindowServer state (lines 13-20, 99-105) so results depend on the machine; the test target is hosted in the app (`TEST_HOST` in project.pbxproj), so running tests launches the real app, including `DisplayModel.init` which re-registers global hotkeys if the user default is set (DisplayModel.swift:56-58). Scheme runs tests non-parallel.

### P2

P2-1. `Int32(point.x)` traps on NaN/overflow: DisplaySystem.swift:152. Clamp/validate, return an error instead of crashing.
P2-2. Mode dedupe collapses distinct modes: DisplaySystem.swift:22-28, 124-126. `ModeSignature` ignores IO flags/bit depth/stretched/HDR/pixel encoding and `ioDisplayModeID`; two modes with the same size/refresh but different attributes collapse and the surviving one may not be what the user wanted. Keep the CGDisplayMode, add flags to the signature or expose variants.
P2-3. Mirrored/secondary displays get a generic name: DisplaySystem.swift:90-91 only uses `NSScreen.localizedName` for screens in `NSScreen.screens`; mirrored displays show "Display <id>". Use `CoreDisplay_DisplayCreateInfoDictionary` (present on this OS [verified-here]) or IOKit EDID product name.
P2-4. Duplicate magic values: hotkey signature `0x4D4D4354` at GlobalDimmingShortcuts.swift:27 and 38; defaults keys `"displayAliases"` (DisplayModel.swift:18, 122) and `"globalDimmingShortcuts"` (56, 135) are bare strings with no versioning, no migration and no single owner.
P2-5. Carbon handler context is an unretained pointer: GlobalDimmingShortcuts.swift:28, 33. Safe today only because the owner lives for the app lifetime. Add `deinit` unregistration or use a retained box. The C callback captures `receiver` into a `Task` (line 30), which will not compile under Swift 6 strict concurrency (project is `SWIFT_VERSION = 5.0`, project.pbxproj:277/340).
P2-6. Hotkey semantics and layout: id 1 (`[`) is +0.1 (more dimming) and `]` is -0.1 (DisplayModel via GlobalDimmingShortcuts.swift:29, 37-40). Typically `]` means "up/brighter"; confirm convention with designer. Key codes are physical ANSI positions; on layouts where `[`/`]` need Option, ⌃⌥[ can be unreachable. Hotkeys are fixed and not user-configurable. RegisterEventHotKey needs no Accessibility permission (correct); media/brightness keys will need a CGEventTap (Input Monitoring / Accessibility) later.
P2-7. `revert()` rewrites every extended display's mode and origin (DisplayModel.swift:286-292) even when only one changed, causing needless modesets/flicker. Restore only the targets diffed in the preview.
P2-8. `DisplayLayout.origins` only supports edge-flush placement aligned on one axis (DisplaySystem.swift:176-183), no offset/centering; `touches` uses exact float equality (238-241, fine for integer points). Acceptable now; revisit for presets.
P2-9. `Display`/`DisplayMode` are not Equatable/Sendable (DisplaySystem.swift:5, 39); DisplayMode wraps `CGDisplayMode`, a non-Sendable CF type. Every refresh republishes `displays` and rebuilds the whole popover. Introduce Sendable value snapshots (mode descriptors) and keep CGDisplayMode inside the backend.
P2-10. `canDisconnect` (DisplayConnection.swift:59-61) only checks that another ID exists in the passed set; the call site filters to active non-mirror displays (87-90), but a remaining virtual/dummy/asleep display counts as "usable". Add usability checks (not virtual, not asleep, has non-zero modes).
P2-11. `DisplayModel.refresh` can trigger `revert()` while the system is still reconfiguring (line 84-87); `revert()` then calls `refresh()` again (line 302). Not an infinite loop (preview cleared first) but it should be a single reconcile step after the reconfiguration callback's end flag.
P2-12. `Task` lifecycle: `revertTimer` (DisplayModel.swift:356-360) and `noticeTimer` (DisplayOverlays.swift:54-58) are properly cancelled and `[weak self]`; the `changeConnection` Task (DisplayModel.swift:223-250) is not stored or cancellable and polls 9 times at 250 ms. Store handles; make the poll an async function with timeout and test with a fake clock.
P2-13. `identify()` numbers displays by position in an array that includes mirrored entries (DisplayModel.swift:101-104); consistent with the list today, but should come from a stable ordering model.
P2-14. exFAT repository: AppleDouble `._*.swift` zero-byte files exist beside every source file. They are gitignored and harmless for Xcode's explicit file references, but a SwiftPM local package (section 2) would glob them. Do package work on an APFS checkout (or run `dot_clean`) and keep derived data on APFS (already documented in AGENTS.md).
P2-15. `UserDefaults.standard` dictionary is fine for 64-char aliases but wrong for presets (structured, versioned, large). See 2.5.

---------------------------------------------------------------------------------------------------
## 2. Architecture proposal

Goals: (1) capability detection and policy separate from presentation, (2) every risky side effect behind a protocol with a real and a simulated implementation, (3) one command surface reused by UI, App Intents, URL scheme and CLI, (4) safe by construction (preview/rollback, rate limits, kill switches).

### 2.1 Layering and targets (Swift Package + thin app)

Create a local Swift package `MMCCore` (new directory, APFS checkout) and keep the app target thin:

- `MMCModel` (pure Swift, no AppKit): DisplayIdentity, TopologySnapshot, ModeDescriptor, ControlKind, CapabilityState, Preset types, layout math (move DisplayLayout and DisplayTopology here), AppError, command types. 100% unit tested, runs under `swift test` without a display session.
- `MMCBackends`: protocols + real implementations (CoreGraphicsBackend, SkyLightConnection, DisplayServicesBrightness, Arm64DDCTransport, IntelDDCTransport, OverlayDimmer, GammaDimmer) + `SimulatedBackend`. Only this target imports private frameworks.
- `MMCServices`: DDCService, PresetStore, PresetApplier, SettingsStore, TransactionCoordinator (preview/keep/revert), CommandRouter, Diagnostics. Depends on protocols only.
- App target: SwiftUI views, `DisplayStore` (@MainActor, Observation) that maps service state to view state, App Intents, URL handler, hotkeys. CLI target `mmc` (command-line tool).

Swift settings: move to Swift 6 language mode per module as each compiles clean (MMCModel first). Keep tests deterministic with an injected `Clock` (use `swift-clocks`-style protocol or Swift's `Clock` generic) so the 15 s revert, DDC rate limits and wake delays are testable instantly.

### 2.2 Identity and capabilities

```swift
struct DisplayIdentity: Codable, Hashable, Sendable {
    var cgUUID: String?            // CGDisplayCreateUUIDFromDisplayID
    var edidUUID: String?          // from CoreDisplay info dictionary / ioreg
    var vendor: UInt32, model: UInt32, serial: UInt32
    var alphanumericSerial: String?
    var productName: String?
    var ioLocation: String?        // IODisplayLocation (port path), a hint, not a key
    var transport: Transport       // .internal, .displayPort, .hdmi, .thunderbolt, .displayLink, .airplay, .virtual, .unknown
    var stableKey: String { ... }  // deterministic hash of the strongest available fields
    func matchScore(against: DisplayIdentity) -> MatchScore  // .exact/.strong/.weak/.ambiguous
}
```
Matching returns ambiguity explicitly (never guesses); preset application asks the user to map ambiguous displays. Matches the report's guidance and the m1ddc selector ladder.

```swift
enum ControlKind { case hardwareBrightness, contrast, volume, mute, inputSource, powerState,
                   softwareDimming, resolution, arrangement, mirroring, softDisconnect, ... }
enum CapabilityState {
  case supported(readback: Bool, range: ClosedRange<Int>?)
  case unsupported(Reason)        // e.g. .noDDCChannel, .transportBlocksDDC(.displayLink), .osSymbolMissing, .disabledByUser
  case unknown                    // not probed yet
  case degraded(lastError: AppError, since: Date)   // circuit breaker open
}
struct DisplayCapabilities { var states: [ControlKind: CapabilityState]; var probedAt: Date; var backend: ControlPath }
```
`CapabilityResolver` is pure: input = identity + OS/arch + probe results, output = capabilities with human-readable reasons. The UI renders reasons ("Unsupported controls are explained in the UI" is already an AGENTS.md requirement). Test with table-driven cases.

### 2.3 Backend protocols (real + simulated)

```swift
protocol DisplayTopologyBackend: Sendable {
    func snapshot() async throws -> TopologySnapshot                  // displays, bounds, mirror sets, current modes
    func events() -> AsyncStream<TopologyEvent>                       // coalesced, begin/end aware
    func modes(for: DisplayIdentity) async throws -> [ModeDescriptor]
    func apply(_ plan: LayoutPlan, scope: ConfigScope) async throws -> ApplyReport   // .appOnly / .permanent
    func restorePermanentConfiguration() async throws                 // CGRestorePermanentDisplayConfiguration
}
protocol DisplayConnectionBackend: Sendable {                        // private-API soft disconnect
    var availability: FeatureAvailability { get }                      // verified/untested/disabled + reason
    func registeredDisplays() async throws -> [DisplayIdentity]
    func setConnected(_ connected: Bool, _ id: DisplayIdentity) async throws
}
protocol HardwareControlBackend: Sendable {                          // DDC, DisplayServices
    func capabilities(for: DisplayIdentity) async -> DisplayCapabilities
    func read(_ c: ControlKind, _ id: DisplayIdentity) async throws -> ControlValue
    func write(_ c: ControlKind, _ v: ControlValue, _ id: DisplayIdentity) async throws
}
protocol DimmingBackend { func setLevel(_ l: Double, for: DisplayIdentity); func clearAll() }
```
Real: `CoreGraphicsBackend`, `SkyLightConnectionBackend`, `DisplayServicesBackend` (built-in/Apple), `DDCBackend` (Arm64DDC / IntelDDC transports behind `DDCTransport`), `OverlayDimmer`/`GammaDimmer`.
Simulated: `SimulatedTopologyBackend` (scripted displays, hot-plug events, injected CGError per step, ID reassignments), `SimulatedMonitor` (a VCP table with ranges, per-command latency, "no readback", "ignores writes", "checksum errors", "disappears on input switch"), `FakeClock`. The simulated stack is also exposed in the app behind a debug launch argument (`--simulate topology.json`) so the UI team can design against any topology without hardware.

### 2.4 DDCService

Swift `actor` per `DisplayIdentity` (or one actor with per-display queues), owning a `DDCTransport`:
```swift
protocol DDCTransport: Sendable {
    func send(_ frame: [UInt8], timeout: Duration) async throws          // write
    func request(_ vcp: UInt8, timeout: Duration) async throws -> VCPReply   // write + wait + read
}
```
Responsibilities:
- Off-main execution only. Each DDC exchange takes tens to hundreds of ms (MonitorControl's defaults: 10 ms before each write, 2 write cycles, 50 ms wait before read, up to 5 attempts, 20 ms between retries [source: Arm64DDC.swift]), so worst case is about half a second per command.
- Rate limiting and coalescing: a per-display serial queue with minimum inter-command spacing (start at 50 ms, per-display tunable), "latest value wins" for slider streams (drop intermediate writes), commands for different VCPs preserved in order.
- Capability probe: read VCP 0x10 (brightness) and 0x12 (contrast), 0x62 (volume), 0x60 (input), 0xD6 (power) via get-VCP; optional capabilities string (0xF3) parsing; record max values (and apply quirk overrides, e.g. max 255 reported but 100 real; Lunar's FAQ documents "non-standard DDC value range" cases [source: lunar.fyi/faq]).
- Readback and verification: after a write, optionally read back (only where probe showed readback works); compare with tolerance; if mismatch, mark `writeUnverified` (UI can say "sent, not confirmed"). Never fail a control just because readback is unsupported (the report: "Brightness can work with missing readback").
- Failure handling: classify errors (`.noChannel`, `.nack`, `.checksum`, `.unsupportedVCP`, `.timeout`, `.displayGone`). Circuit breaker: N consecutive failures opens the breaker for that control with exponential backoff, and marks capability `.degraded` so the UI explains it; healthy controls remain usable (report: "preserve healthy controls after failures").
- Wake/hot-plug: gate on topology-settled + a configurable post-wake delay (default 3 s, matches the Lunar workaround [source]); invalidate cached IOAVService/framebuffer handles on topology change.
- Per-display kill switch and "DDC disabled" setting (Lunar documents some monitors with firmware bugs where DDC must be disabled completely [source: lunar.fyi/faq]).
- Observability: every command logged (VCP, value, attempt count, latency, result) with identity hashed.

### 2.5 Presets store and settings persistence

Persistence split:
- `SettingsStore` protocol (UserDefaults implementation + in-memory test implementation) for simple flags, typed keys in one enum. Migration step reads legacy `displayAliases` and `globalDimmingShortcuts` once, writes the new schema, keeps the legacy key for one release for downgrade safety.
- `PresetStore` (JSON, `~/Library/Application Support/<bundle id>/presets.json`, Codable, `schemaVersion`, atomic write via temp file + rename, backup of the previous file, corruption recovery that keeps the bad file as `.corrupt-<date>` and starts empty). Do not store presets or aliases in UserDefaults dictionaries.
- Alias store keyed by `DisplayIdentity.stableKey`.

```swift
struct Preset: Codable, Identifiable {
    var id: UUID; var name: String; var schemaVersion: Int
    var displays: [PresetDisplay]       // identity + role
    var layout: LayoutSpec              // main, relative placement or absolute origins, mirror sets
    var modes: [DisplayIdentity.Key: ModeSelector]   // width/height/scale/refresh criteria, not mode IDs (IDs change)
    var hardware: [DisplayIdentity.Key: [ControlKind: ControlValue]]   // brightness, contrast, volume, input...
    var dimming: [DisplayIdentity.Key: Double]
    var matchPolicy: .requireAll / .bestEffort
}
```
`PresetApplier` is a pure planner: `plan(preset, snapshot) -> ApplyPlan` with ordered steps (connect/disconnect, mirror, mode, origin, main, DDC writes, dimming), each tagged `reversible` or not and `hardware` or `display-config`. Executor runs steps with the TransactionCoordinator for display-config steps (preview/rollback) and DDC steps afterwards (best effort, per-step result). Output is an `ApplyReport` (applied, skipped with reason, failed with error) so the UI can show "what changed or failed" per the report. Missing/ambiguous monitors produce a "needs mapping" result rather than a guess. Input switching steps are always last, never auto-applied on connect without explicit user opt-in, and require a visible recovery note (monitor OSD/buttons) because a wrong input can leave a monitor showing another computer.

### 2.6 Safety layer

- `TransactionCoordinator`: the extracted preview/keep/revert machine from DisplayModel (injected backend + clock). Invariants (all unit tests): preview state is never cleared before restore succeeds; restore failure falls back to `restorePermanentConfiguration()`; only one transaction at a time; topology change during preview triggers a single reconcile after the reconfiguration end flag; the timer duration and "last usable display protected" are explicit.
- Panic recovery: launching with `--restore-displays` (or a hotkey, or a menu item reachable without the popover) calls `CGRestorePermanentDisplayConfiguration()` and reconnects every software-disconnected display.
- `PrivateAPI` registry: per-feature enum {verified, untested, disabled}, keyed by (macOS build, arch). Verified builds are those in a checked-in table updated per release. Unknown future builds default to "untested": the feature stays usable but behind an explicit user opt-in, with logging. A shipped deny-list can switch a feature off. This replaces `isAvailable`.
- Optional hardening for the riskiest private calls: execute CGS mutation in an XPC/helper process so a fault does not take down the app. Not needed for v1; keep the call site behind `DisplayConnectionBackend` so it can be moved later.

### 2.7 Automation surface (single command path)

One `MMCCommand` enum + `CommandRouter` actor. All entry points call the router; the UI is just another client.
- App Intents (macOS 13+, fine on 14): `DisplayEntity: AppEntity` + `EntityQuery` (built from identity + alias), `PresetEntity`; intents: ApplyPreset, SetBrightness, SetVolume, SwitchInput, SetDimming, Disconnect/Reconnect. Intents return structured results and map errors to `LocalizedError`. Run in-process in the menu bar app (`openAppWhenRun = false` where the app is already running; intents may need to launch it).
- URL scheme `mmc://` (register in Info.plist; for an LSUIElement app handle via an NSApplicationDelegate `application(_:open:)`, because SwiftUI `.onOpenURL` needs a live scene): `mmc://preset/apply?name=`, `mmc://brightness?display=&value=`. Security: any webpage can open a URL, so default to a safe allow-list (apply preset, dimming, brightness) and require confirmation or a per-action opt-in for input switching and disconnect.
- CLI `mmc`: one DDC owner is required (two processes sending DDC concurrently is a bug source), so the CLI does not touch hardware. It talks to the running app over a Unix domain socket in `~/Library/Application Support/<bundle id>/` (0600) or an NSXPC mach service, launches the app if needed, and prints JSON (`--json`) with stable exit codes. Embedded at `Contents/Helpers/mmc` (signed with the app) and symlinked by an "Install CLI" action. The CLI also has `mmc displays`, `mmc simulate` hooks for tests.
- Global hotkeys: keep Carbon `RegisterEventHotKey` (no permission prompt) for configurable user shortcuts; add an optional CGEventTap for media/brightness keys (needs Input Monitoring or Accessibility; request lazily, explain denial; MonitorControl documents Accessibility is only needed for native Apple keys [source: MonitorControl README]).

### 2.8 Presentation boundary

`DisplayStore` (@MainActor, Observation) holds `[DisplayViewState]` built from snapshot + capabilities + settings; every control exposes `state: CapabilityState` + `explanation: String?`. No view calls CoreGraphics, IOKit, or defaults. The MacDesigner output attaches to this view-state contract.

---------------------------------------------------------------------------------------------------
## 3. Feasibility research: DDC/CI and brightness paths

Summary: hardware brightness, contrast, volume, mute and input switching are feasible on both Apple silicon and Intel for non-Apple monitors on direct DisplayPort/USB-C/HDMI links, via undocumented APIs that existing open-source apps already use. Apple's own displays and built-ins use a different path (DisplayServices). Success is per command, monitor, firmware and link, so the design must probe, verify and degrade per control.

### 3.1 Apple silicon DDC (IOAVService)

- Mechanism [source: MonitorControl Arm64DDC.swift, m1ddc README]: find IORegistry `DCPAVServiceProxy` entries whose `Location` property is `"External"`, create an `IOAVService` with `IOAVServiceCreateWithService`, then speak DDC/CI over I2C with `IOAVServiceWriteI2C(service, 0x37, 0x51, buf, len)` and `IOAVServiceReadI2C(service, 0x37, 0, buf, len)`.
- Frame (set-VCP): bytes `[0x80 | (n+1), n, VCP, valueHi, valueLo, checksum]` where the checksum is XOR seeded with (0x37<<1 ^ 0x51) for writes; reads use seed 0x50 over the reply (11-byte reply buffer). Reply layout: max at bytes 6-7, current at 8-9 (MonitorControl `read()` [source]).
- Display matching: services have no CGDirectDisplayID. MonitorControl pairs each `DCPAVServiceProxy` with the preceding framebuffer node (`AppleCLCD2`/`IOMobileFramebufferShim`) and scores matches between CoreDisplay's info dictionary (`CoreDisplay_DisplayCreateInfoDictionary`) and ioreg properties: EDID UUID, IODisplayLocation, product name, serial; greedy highest-score assignment with a "taken" set [source: Arm64DDC.swift]. It also has a hard-coded "dummy" quirk list (e.g. an AOC model) [source]. Implement the same scoring, but keep it as pure testable code fed by a snapshot of ioreg properties (so ambiguous cases are unit-testable offline).
- On this machine [verified-here]: IOAVService symbols resolve from both IOKit and CoreDisplay; ioreg shows `DCPAVServiceProxy` with Location "External" and one "Embedded". I did not send any DDC frame (no writes were authorized for a read-only audit).
- m1ddc supports displays whose input is currently on another source: "A monitor showing another computer can disappear from the macOS display list while its DDC link remains available" and offers a direct scan of up to eight external DDC services [source: m1ddc README]. Whether DDC is answered on an inactive input is model-dependent. This is directly relevant to the app's shared-HDMI use case (use the DDC path to bring the monitor back, or to read the current input).
- Input values: standard MCCS input select VCP 0x60 (DP1=15, DP2=16, HDMI1=17, HDMI2=18, USB-C=27 per m1ddc), with vendor variants (e.g. alternate LG codes 144/145/208/209/210; Dell PBP/KVM; ASUS KVM) [source: m1ddc README]. So input switching needs a per-model mapping table plus user-labelled inputs, and a probe that reads the current input before writing.
- Pitfalls [source: README/BetterDisplay]: HDR can restrict hardware brightness; DDC channel "available" does not prove a monitor accepts a command; some monitors accept commands without readback.

### 3.2 Intel DDC (IOFramebuffer / I2C)

- Mechanism [source: MonitorControl IntelDDC.swift]: get the display's IOFramebuffer service (via `CGSServiceForDisplayNumber`, falling back to IORegistry matching on vendor/product/serial plus unit number from `IODisplayLocation`), enumerate buses with `IOFBGetI2CInterfaceCount`, `IOFBCopyI2CInterfaceForBus`, and send `IOI2CRequest` with `sendAddress 0x6E`, `replyAddress 0x6F`, `replySubAddress 0x51`; transaction type chosen from `IOFramebufferI2CInterface` supported types (`kIOI2CDDCciReplyTransactionType` preferred, else `kIOI2CSimpleTransactionType`). Set-VCP frame `[0x51, 0x84, 0x03, VCP, hi, lo, checksum]` with checksum seeded 0x6E; get-VCP frame `[0x51, 0x82, 0x01, VCP, chk]` and an 11-byte reply, checksum seed 0x50 (reply type byte must be 0x02, result byte 0x00) [source].
- Same retry/sleep structure as Arm64 (10 ms before write, 2 write cycles, multiple read tries).
- I cannot test this: no Intel hardware here [unverified]. The project builds arm64-only today in Debug; confirm with `ARCHS`/`ONLY_ACTIVE_ARCH` that Release produces a universal binary and that the Intel path compiles even where it can't run. Keep the transport behind `DDCTransport`; the Intel path can ship later with a "not validated" capability label.

### 3.3 Built-in and Apple displays (DisplayServices)

- `DisplayServicesGetBrightness(displayID, &Float) -> Int32` and `DisplayServicesSetBrightness(displayID, Float)`, plus `DisplayServicesCanChangeBrightness`, drive the same brightness as the system slider; they are required on Apple silicon (older `CoreDisplay_Display_SetUserBrightness` is "no way to tell if setting was successful ... Brightness changes aren't reflected in System Preferences immediately ... don't work on Apple Silicon" per nriley/brightness [source: brightness.c comments]).
- Verified here: symbols present, GetBrightness on the built-in returned 0.724 with rc 0; same call on the non-Apple external returned rc 1000 [verified-here]. So use rc != 0 plus `CanChangeBrightness` to route: DisplayServices for built-in and Apple/LG-UltraFine-class displays, DDC for others.
- `DisplayServicesBrightnessChanged` is absent on macOS 27.2.1 [verified-here]; the pattern "call BrightnessChanged after set so HID auto-brightness doesn't revert" (MacBrightnessKit comment [source]) must be optional per symbol. Keep a fallback to `CoreDisplay_Display_SetUserBrightness` [source: brightness.c; present here].
- `DisplayServicesRegisterForBrightnessChangeNotifications` exists [verified-here]; useful to mirror system brightness changes (brightness sync) instead of polling.
- MonitorControl's own description confirms the split: "DDC for external displays (brightness, contrast, volume), native Apple protocol for Apple and built-in displays, Gamma table control for software dimming, shade control for AirPlay, Sidecar and DisplayLink devices and other virtual screens", and combined hardware + software dimming below the minimum hardware brightness [source: MonitorControl README]. This matches the app's existing overlay dimming ("shade") and implies the capability model above.
- XDR/HDR upscaling is a separate feasibility item (BetterDisplay Pro territory); do not promise it in the first plans.

### 3.4 How MonitorControl and Lunar do it (and what to copy)

- MonitorControl: Arm64DDC + IntelDDC + Apple-native + gamma + shade (above). Per-display retry/sleep tuning in advanced settings; "Show advanced settings" for timing [source: README].
- Lunar [source: lunar.fyi/faq, lunar.fyi/pro via the project's report]: hardware DDC with per-display overrides (DDC min/max range, "Delay DDC after wake"), software dimming through gamma tables, known gamma bug where `CGDisplayRestoreColorSyncSettings()` sometimes zeroes the tables and shows black (they detect and re-apply a default table), firmware-bug advice to disable DDC for specific monitors, adaptive/sync features, disconnect/blackout features.
- Takeaways to adopt: per-display DDC enable/range/timing/wake-delay overrides; layered dimming (hardware first, software below the floor); a quirks table keyed by EDID vendor/product; treat gamma dimming as risky (needs zero-table detection) and keep the existing overlay as the safe default.

### 3.5 Known pitfalls (design for these)

- Docks/adapters/KVMs: a dock "can carry video while blocking or misrouting" DDC; brightness and volume can behave differently; compare direct vs dock with the same cable/input [source: BetterDisplay dock guide]. DisplayLink is not a native DDC path (separate driver; Synaptics offers its own brightness/contrast in some configurations [source: report]). Expect `.unsupported(.transportBlocksDDC)`.
- HDMI on Apple silicon: DDC over HDMI depends on the Mac's port/adapter and the monitor; m1ddc says it supports "supported built-in HDMI ports" [source: m1ddc README]; behaviour on specific Mac models is [unverified], so the matrix (section 4, M-series tests) must record per-port results.
- Wake: DDC right after wake often fails; delay (see P1-3).
- Firmware: some monitors NACK, ignore or mis-scale VCP values (Lunar FAQ: brightness max 255 vs 100, or 37) [source].
- Monitors that power-cycle or switch input drop off the display list; DDC may still answer (m1ddc "display list all").
- Concurrency: two clients talking DDC simultaneously cause garbage replies; a single owner actor is mandatory (rationale for CLI-via-app).
- Persistent writes: avoid writes that go to monitor NVRAM repeatedly (brightness is fine; avoid hammering power/standby or custom VCPs). EDID overrides and firmware-level writes are explicitly out of scope (the report calls them a separate hardware project).
- Permissions: DDC via IOAVService/IOFramebuffer needs no entitlement or TCC prompt in a non-sandboxed Developer ID app [unverified for macOS 27; test on a signed notarized build, backlog F2]. The App Sandbox blocks IOKit user-client access to these services in practice, which is why Mac App Store is out.

---------------------------------------------------------------------------------------------------
## 4. Phased backlog

Conventions. Each task is small enough for one branch/commit. Test approach: U = unit test with simulated backend (no hardware, runs in `swift test`/`xcodebuild test`), M = manual hardware test (record Mac model, macOS build, display model, connection path per AGENTS.md). Commits follow the repo rule: one-line message, author S M Ibrahim <smibrahim@gmail.com>. Every task keeps `xcodebuild ... test` green.

### Phase A: Foundations and safety (no new features)

A1. Decide identity and release metadata.
- Do: pick final bundle id and display name, set DEVELOPMENT_TEAM, enable hardened runtime for Release, add Info.plist keys (LSMinimumSystemVersion 14.0), a migration shim that reads the old `local.macmonitorcontrol.app` defaults domain.
- Accept: Release build shows `flags=0x10000(runtime)` in `codesign -dv`; legacy aliases and the shortcut flag survive an app upgrade test.
- Test: U (migration with an in-memory defaults), M (install old build then new).

A2. Introduce `os.Logger` + structured `AppError`.
- Accept: every `catch` in DisplayModel logs category + CG error code + remediation text; serials/UUIDs redacted (hashed) in logs; `error` becomes an array/queue so errors aren't overwritten.
- Test: U (error mapping table).

A3. Extract `TransactionCoordinator` (preview/keep/revert) from DisplayModel with injected backend protocol and clock.
- Accept: behavior parity; fixes P0-1 (preview only cleared after successful restore, `CGRestorePermanentDisplayConfiguration` fallback); tests: revert with empty verified set, revert throws, topology change mid-preview, double start, keep failure, timer expiry via fake clock, 15 s exact.
- Test: U (new SimulatedTopologyBackend); M-A3 (real mode change + yank cable during preview, confirm recovery).

A4. Introduce `DisplayTopologyBackend` protocol + `CoreGraphicsBackend` + `SimulatedTopologyBackend`; DisplayModel talks only to the protocol.
- Accept: no direct `CG*` calls in DisplayModel; existing 14 tests still pass; new tests can script hot-plug and ID reassignment.
- Test: U.

A5. `PrivateAPI` registry (P0-2).
- Accept: resolution is optional and typed per symbol; per-feature availability {verified, untested, disabled} by macOS build; kill switch in settings and via defaults; startup self-test compares `CGSGetDisplayList` ⊇ `CGGetOnlineDisplayList`; UI reads `FeatureAvailability` with a reason instead of `isAvailable`. Verified-build table seeded with 27.2.1 (this audit) only.
- Test: U (table logic, fake resolver returning nil symbols); M (run on 14.x/15.x/26.x when machines are available).

A6. `DisplayIdentity` + store keyed by identity (P1-1, P1-8).
- Accept: dimming, selection, aliases keyed by `stableKey`; ID reassignment test (display keeps dimming and alias after ID change); duplicate/ambiguous monitors produce `.ambiguous`, not a guess.
- Test: U (extend DisplayTopologyTests/DisplayConnectionTests); M (sleep/wake, hot-plug with two identical monitors).

A7. Reconfiguration events: use `CGDisplayRegisterReconfigurationCallback`, 300 ms debounce, wake sequence refresh at +0.5/+2/+5 s, session-switch handling (P1-2, P1-3). Make mode enumeration lazy and cached.
- Accept: a burst of 20 notifications produces one refresh; mode list is computed only when the selected display changes or the topology changed; no CG call on the main actor.
- Test: U (fake clock + event stream); M (wake from sleep with 2 displays, log timing).

A8. Settings/Presets persistence layer (`SettingsStore`, JSON store with schema version, atomic write, corruption recovery, migration from legacy keys) (P2-4, P2-15).
- Accept: round-trip, forward-compat (unknown fields preserved or ignored per schema version), corrupt file preserved and app starts clean.
- Test: U (temp directories).

A9. Test harness hygiene: make live-WindowServer tests opt-in (env var) so default `test` is deterministic; stop the test host from registering hotkeys/overlays (launch argument `--unit-testing` disables side effects) (P1-10). Consider converting to an unhosted package test target after A4.
- Accept: `swift test` runs `MMCModel`/`MMCServices` with no display session.
- Test: U.

A10. Disconnect lifecycle fixes: Forget action, Reconnect All, persisted "was disconnected" record, last-usable-display check hardened (P1-4, P2-10, P1-5 queueing).
- Accept: stale entry removable; reconnect works after simulated unplug; `canDisconnect` rejects virtual/asleep remaining display.
- Test: U; M-A10 (HDMI monitor: software disconnect, switch monitor to other input, reconnect; also quit app while disconnected and verify the display returns; sleep/wake while disconnected).

### Phase B: Software dimming hardening and quick wins

B1. `DimmingBackend` protocol; `OverlayDimmer` keyed by identity; persistence of levels per display; restore on relaunch/wake; central limit constant.
- Accept: level survives ID change and relaunch; `sharingType = .none` decision made with designer (screenshots undimmed or dimmed).
- Test: U (fake backend); M-B3 (overlay vs menu bar, fullscreen Spaces, screenshot, screen recording).

B2. Hotkey service refactor: configurable shortcuts model, retained-context Carbon handler with `deinit`, layout-independent key capture, conflict detection (P2-5, P2-6).
- Accept: user can rebind; registration failure leaves previous binding; no pointer dangling after unregister.
- Test: U (registration abstracted behind protocol); M (non-US layout).

B3. Optional `GammaDimmer` behind a setting, with zero-table detection and auto-restore (Lunar gamma bug [source]).
- Accept: disabled by default; if all gamma entries read as 0 the app restores a default table within 1 s.
- Test: U (fake gamma reader); M (custom ICC profile display).

### Phase C: Hardware brightness for built-in/Apple displays (lowest risk hardware)

C1. `DisplayServicesBackend` (optional symbol resolution, `CanChangeBrightness`, Get/Set, optional BrightnessChanged, CoreDisplay fallback).
- Accept: capability `.supported(readback: true)` for built-in; read value matches System Settings within 2%; set persists after 10 s without HID reverting; external non-Apple returns `.unsupported(.noNativePath)`.
- Test: U (fake symbols incl. missing BrightnessChanged); M-C1 (MacBook built-in, Studio Display / XDR if available; auto-brightness on and off).

C2. Brightness notification subscription (`RegisterForBrightnessChangeNotifications`) to keep UI in sync.
- Accept: moving the system slider updates the app within 500 ms.
- Test: M.

### Phase D: DDC on Apple silicon (core of the hardware scope)

D1. `DDCFrame` codec (pure): build/parse get/set VCP frames for both transports, checksums, reply validation.
- Accept: byte-exact golden vectors for set brightness 50, get brightness, bad checksum, unsupported VCP reply, short reply.
- Test: U.

D2. `IOAVServiceTransport` (Arm64) + `Arm64ServiceMatcher` (pure scoring over an `IORegSnapshot` struct) with unit-testable matching.
- Accept: matcher selects the right service for fixtures: single monitor, two identical monitors, hub, monitor on inactive input; read-only probe on real hardware returns VCP 0x10 max/current.
- Test: U (matcher fixtures captured from `ioreg -r -c DCPAVServiceProxy` and `-c AppleCLCD2` with serials redacted); M-D2 (real DDC read on this M4 Pro external; no write yet).

D3. `DDCService` actor: serial queue, rate limiter, coalescing, retries, error classification, circuit breaker, wake gate (section 2.4).
- Accept: 100 slider updates in 1 s become at most N writes with the final value last; breaker opens after 5 failures and recovers; commands never overlap per display; main thread never blocks.
- Test: U (SimulatedMonitor + FakeClock, failure injection).

D4. Capability probe + persisted per-display capability cache and override store (max range, disabled flag, wake delay).
- Accept: probe distinguishes no-channel / unsupported-VCP / read-failed-but-write-ok (write-only mode) / full; capability reasons are human-readable strings from a table.
- Test: U; M-D4 across monitors.

D5. Hardware brightness + contrast + volume + mute writes with readback verification where available.
- Accept: write then read within tolerance; "sent but unverified" state when no readback; values clamped to probed range; no write when capability is not supported.
- Test: U; M-D5 (record Mac model, macOS, monitor model, port path: USB-C/DP, direct HDMI).

D6. Brightness model combining hardware + software: hardware floor then overlay dimming (MonitorControl-style [source]); single logical slider API in the model.
- Accept: logical level mapping unit-tested, monotonic, reversible.
- Test: U; M.

D7. Input source switching (VCP 0x60) with per-model mapping table, user-labelled inputs, read-current-before-write, and safety copy ("use the monitor's buttons to recover"). Confirm-before-switch and rate limit.
- Accept: only offers inputs reported/known for that model; never auto-fires from presets without opt-in; logs the result.
- Test: U (mapping + guard rails); M-D7 (shared HDMI/DP monitor: switch away and back using DDC; verify behavior of display list on switch).

D8. Inactive-input discovery: enumerate DDC services without matching CGDisplays (m1ddc `list all` behavior [source]) to control a monitor that disappeared from macOS.
- Accept: a disconnected/other-input monitor with an answering DDC link is listed and can switch input back.
- Test: M-D8 (model-dependent; record which monitors answer).

### Phase E: Intel path

E1. `IOFramebufferTransport` (Intel) behind `DDCTransport`; compiled for both archs, enabled only on x86_64.
- Accept: universal Release builds; frame codec reuse from D1; capability label "unvalidated" until M-E1 passes.
- Test: U (codec/transport via fake I2C); M-E1 (Intel Mac needed; if none available, ship disabled-by-default and mark in release notes).

### Phase F: Presets and automation

F1. Preset schema + planner (`PresetApplier.plan`), identity mapping UI contract (ambiguity results), `ApplyReport`.
- Accept: planner tests: missing monitor, ambiguous identical monitors, changed ID, mode selector fallback (nearest refresh), layout conflict, hardware-only preset.
- Test: U.

F2. Preset executor using TransactionCoordinator for display-config steps and DDCService for hardware steps; per-step results; rollback of display-config on failure.
- Accept: partial failure leaves a usable display; report lists applied/failed; dry-run mode.
- Test: U (simulated); M-F2 (two-monitor desk preset, apply, cable pull, reapply).

F3. `CommandRouter` + App Intents (Display/Preset entities; ApplyPreset, SetBrightness, SwitchInput, SetDimming).
- Accept: actions appear in Shortcuts.app; invalid display gives a typed error; works while popover is closed.
- Test: U (router); M (Shortcuts run).

F4. URL scheme with allow-list and confirmation gating for dangerous verbs.
- Accept: `mmc://preset/apply?name=Desk` works from Terminal `open`; `mmc://input?...` prompts unless enabled in settings; malformed URLs ignored and logged.
- Test: U (parser/allow-list); M.

F5. CLI `mmc` + socket/XPC server in the app, JSON output, stable exit codes, `mmc displays`, `mmc preset apply`, `mmc brightness`, `mmc input`, `mmc restore`.
- Accept: CLI works when app is not running (launches it), serializes with UI actions, refuses concurrent DDC.
- Test: U (protocol), M (scripts, SSH session without WindowServer returns a clear error).

F6. Apply-on-topology-change rules (auto-apply preset when a known monitor connects), with a global off switch and a 10 s cooldown against loops.
- Accept: no apply loops; user-visible log entry.
- Test: U (fake events); M.

### Phase G: Quality, diagnostics, release

G1. Diagnostics export (JSON + text) with serial redaction; "Copy diagnostics" for bug reports; hardware test matrix template (Mac model, macOS build, monitor, link, results) committed under docs/.
G2. Accessibility audit of announced state changes (engineering hooks only; UI by MacDesigner).
G3. Swift 6 language mode for MMCModel/MMCServices; strict concurrency clean.
G4. CI (GitHub Actions on macOS runner): build + unit tests with simulated backend; lint; artifact for notarization dry run.
G5. Release pipeline (section 5): archive, sign, notarize, staple, DMG, Sparkle appcast, smoke test on a clean macOS account.

---------------------------------------------------------------------------------------------------
## 5. Distribution plan (Developer ID, direct download)

Decisions already made: direct distribution, undocumented APIs allowed, DDC in scope, so no App Sandbox.

1. Signing identity and project settings
- Enroll/confirm Apple Developer Program team; create a "Developer ID Application" certificate (and "Developer ID Installer" only if a .pkg is wanted).
- Release configuration: `CODE_SIGN_STYLE = Manual` (or Automatic with the team), `CODE_SIGN_IDENTITY = Developer ID Application`, `ENABLE_HARDENED_RUNTIME = YES`, `OTHER_CODE_SIGN_FLAGS = --timestamp`, `ARCHS = arm64 x86_64` (universal), `ONLY_ACTIVE_ARCH = NO`. Final bundle id from A1. Do not ship the `get-task-allow` entitlement (Xcode adds it only for Debug; the Debug product here had it).
- Keep derived data/archives on APFS (exFAT AppleDouble files break sealing).

2. Entitlements
- `com.apple.security.app-sandbox`: absent (non-sandboxed). Sandbox would block IOKit access used by DDC and arbitrary dlopen of private frameworks.
- Hardened Runtime exceptions: none expected. `dlopen` of system frameworks (SkyLight, DisplayServices, CoreDisplay) is allowed because they are Apple-signed platform libraries; library validation only rejects non-Apple, differently-signed third-party libraries. Do not add `com.apple.security.cs.disable-library-validation` unless a third-party embedded framework needs it (Sparkle is signed with the same team, so it doesn't). [unverified on macOS 27: verify with a hardened + notarized build, backlog G5.]
- No `com.apple.security.device.*` entitlements needed. No TCC prompt for DDC [unverified on 27]. Input Monitoring/Accessibility only if the media-key tap is added (request lazily with `usage descriptions`); Screen Recording only if capture features are ever added. Add `NSAppleEventsUsageDescription` only if AppleScript is used.
- Private API use is not blocked by notarization (notarization is a malware scan, not an API review) but it is the reason this can never go to the Mac App Store.

3. Notarization
- `xcodebuild archive` then `xcodebuild -exportArchive` with `method=developer-id`, then zip/DMG, `xcrun notarytool submit --wait` (App Store Connect API key or app-specific password stored in a keychain profile via `notarytool store-credentials`), `xcrun stapler staple` on the app and the DMG, verify with `spctl -a -vvv -t exec` and `codesign --verify --deep --strict`. Notarization requirements: hardened runtime, secure timestamp, no get-task-allow [source: Apple notarization docs].
- Sign nested code inside-out (Sparkle XPC services/Autoupdate, embedded `mmc` CLI helper) before the app.

4. Updates (Sparkle 2)
- Add Sparkle via Swift Package; generate EdDSA keys with `generate_keys` (private key in the keychain; back it up offline), put `SUPublicEDKey` and `SUFeedURL` in Info.plist; host `appcast.xml` over HTTPS (GitHub Pages or a release asset); sign each archive with `sign_update` and publish `<enclosure sparkle:edSignature=...>`. Sparkle docs: enabling library validation (part of hardened runtime, required for notarization) means the framework must be signed with the same team identity; EdDSA signature plus Developer ID signature allow key rotation of one of them at a time [source: sparkle-project.org/documentation].
- Menu-bar app specifics: use `SPUStandardUpdaterController`, a "Check for Updates…" item, automatic checks off by default (README promises "no network client", so updates must be an explicit opt-in and the README Privacy section must be updated).
- Alternative: Homebrew cask pointing at the notarized DMG, no in-app updater. Lower effort, no network code in the app.

5. Release checklist (automate in a script under `scripts/`, run from an APFS clone)
- bump MARKETING_VERSION/CURRENT_PROJECT_VERSION; update the PrivateAPI verified-build table; run unit tests; archive; notarize; staple; DMG; sign appcast item; smoke test on a clean macOS account: launch, menu bar item appears, brightness read, preview/revert, disconnect/reconnect; publish release notes including supported/unsupported hardware and the macOS builds verified.
- Re-verify private-API behavior on each new macOS beta before the release that supports it; ship deny-list changes via app update.

6. Docs/legal
- README currently says "distributed as source" and "Disconnect uses an undocumented macOS API"; update for binary distribution, add notarization/Gatekeeper note, privacy statement (no telemetry; Sparkle's network check if enabled), and a hardware support grid (from the matrix).

---------------------------------------------------------------------------------------------------
## 6. Summary and top risks

Summary
- The current app is small and its pure logic (layout math, identity/topology matching) is solid with 14 passing tests, verified by running them here (M4 Pro, macOS 27.2.1). The 10x path is: (1) make the risky parts testable by extracting a transaction coordinator and backend protocols, (2) fix the revert/identity/wake bugs, (3) add DisplayServices and DDC behind a capability model, (4) presets and a single command surface for Shortcuts, URL and CLI, (5) ship a signed, notarized, hardened, universal build with Sparkle or a Homebrew cask.
- I probed this Mac read-only: all private symbols needed for disconnect, DisplayServices brightness and IOAVService DDC are present, built-in brightness reads correctly (0.724), the external monitor is not a DisplayServices target (rc 1000) and exposes an `External` DCPAVServiceProxy, and `DisplayServicesBrightnessChanged` no longer exists on macOS 27.2.1. No DDC frame was sent and no setting was changed.

Top risks
1. Private API drift (CGS disconnect, DisplayServices, IOAVService): a future macOS can change signatures or remove symbols (already seen with BrightnessChanged). Mitigation: A5 registry, per-build verification, kill switch, fallbacks, run each beta.
2. Recovering from a bad display state: current revert has an abandonment path (P0-1) and the confirmation UI may not survive a popover dismissal. Mitigation: A3 coordinator with `CGRestorePermanentDisplayConfiguration` fallback, panic restore, app-only scope for risky operations.
3. DDC variability: monitors, firmware, docks, HDMI, wake timing and identical monitors produce per-command failures that look like app bugs. Mitigation: per-control capability states, probing, readback-optional design, circuit breaker, quirks and overrides, honest "unsupported because..." reasons, and a recorded hardware matrix before promising support.
4. Wrong-monitor targeting: Arm64 service-to-display matching and presets with identical monitors can write to the wrong device (input/volume). Mitigation: DisplayIdentity with explicit ambiguity, fixture-based matcher tests, never guess, confirm destructive controls.
5. Intel path unvalidated: no Intel hardware here. Ship disabled or "unvalidated" until tested.
6. Release hygiene: placeholder bundle id (settings/login item/Sparkle identity migration), no hardened runtime, no signing identity, arm64-only Debug. Decide identity first (A1).
7. URL scheme/CLI as an attack surface: web pages can trigger `mmc://`; allow-list and confirmation gating required.
