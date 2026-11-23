# MacMonitorControl — UX/UI review and redesign spec

Author: MacDesigner · Date: 2026-11-23 · Status: proposal for MacDevs (no project files were modified)
Inputs reviewed: README.md, AGENTS.md, reports/Mac display utility features.md, Sources/MacMonitorControl/*.swift (UI in MacMonitorControlApp.swift, behavior in DisplayModel.swift / DisplayConnection.swift), docs/screenshots/connected-light.png, docs/screenshots/shared-display-dark.png.
Companion files: mockup-panel.html (open in Safari/Chrome), mockup-panel.png (rendered, 2x), tools/ (contrast + SF Symbol availability checks used for this spec).

Method note: findings come from the two screenshots plus code reading. I did not run the app on hardware. Items marked (verify) depend on runtime behavior that has to be confirmed on a Mac with an external display.

---

## Part 1 — Review of the current UI

### What already works (keep these)
- Timed 15 s keep/revert for mode, layout and mirroring, applied `.forAppOnly` until confirmed. This is the right safety model.
- The Disconnect button is disabled with an explanation when it would remove the last desktop display (`canDisconnect`).
- Rows show selection with a checkmark as well as tint, so selection does not depend on color alone. Rows have `.isSelected` traits and `"Display N"` labels.
- Reduce Motion is respected everywhere animation is used.
- The light-mode accent #0A615A has 7.3:1 contrast on white, and dark-mode #5ED6C2 has 7.2:1 on a dark card. Teal works as the brand color.
- Hardware and software are named separately ("Software dimming"), which follows AGENTS.md.

### P0 — safety and data-loss risks (fix before adding features)

P0-1 The keep/revert prompt is only visible inside the menu bar panel.
- Where: `confirmation` view in MonitorMenu. Behavior is in `startPreview` and `revert` in DisplayModel.
- Problem: the prompt exists only in the MenuBarExtra window. That window closes when focus moves away. A display reconfiguration can also move it or close it (verify). If the selected mode leaves the screen showing the panel black or out of range, the user can't see Keep or Revert. They can only wait out the timer. `Keep` has no Return shortcut. `Revert` uses Esc, but Esc also closes a MenuBarExtra window.
- Why it matters: HIG says that when a change can make the Mac unusable, the confirmation must be reachable. macOS System Settings shows a confirmation on the affected display.
- Fix: add an on-screen confirmation HUD. Show it on every display that is still active, centered, above all windows. Give it its own key window so Return keeps and Esc reverts. Keep the in-panel banner as a mirror of the same state. Update the menu bar icon during the countdown (spec in Part 2, section 7).

P0-2 After the app quits, relaunches or crashes, a disconnected display can be left with no way back.
- Where: `disconnectedDisplays` is an in-memory `@Published` array in DisplayModel. Nothing persists it. `softwareDisconnectedIDs` is checked only when that array is non-empty.
- Problem: a user disconnects the shared HDMI monitor, quits the app (⌘Q is one keystroke away) or updates it, then relaunches. The app no longer lists the monitor, so the panel has no Reconnect button. The private API state can outlive the process (verify per macOS version). The only way back is unplugging the cable or rebooting.
- Fix: (a) persist the identities of disconnected displays (UUID, vendor/model/serial, name) to UserDefaults when disconnecting, and rehydrate them on launch. (b) When quitting with any app-disconnected display, show an alert: "Reconnect “Samsung HDMI” before quitting?" with [Reconnect and Quit] (default), [Quit Anyway], [Cancel]. (c) Add "Reconnect All Displays" to the gear menu and a global shortcut (default ⌃⌥⌘R, configurable). (d) Show a menu bar icon badge while any display is disconnected by the app.

P0-3 Disconnect happens immediately on one click, with no confirmation or explanation.
- Where: `disconnectControl`. It is a bordered button placed next to ordinary settings and styled like the Display mode picker.
- Problem: the action is high-consequence and uses an undocumented API. The screen goes dark and windows move. The user is not told this, or how to reverse it, before clicking.
- Fix: open a confirmation popover anchored to the button (spec in Part 2, section 8). It includes a "Don't ask again" checkbox and a reversal explanation. After disconnecting, the display moves to an "Off the desktop" section with a prominent Reconnect button. A disconnected state also appears in the menu bar icon.

### P1 — usability, IA and accessibility

P1-1 The Display settings section doesn't say which display it edits. The heading is the generic "Display settings". The link back to the selected row is a checkmark about 250 pt higher, often scrolled out of view. Fix: put controls inside a per-display card whose header is the display's name. Remove the master–detail split.

P1-2 The most frequent task takes extra steps. Brightness for display 2 currently means: select row 2, scroll down, find the slider. Fix: give every display card a brightness slider that is always visible, as Control Center's Display module does. Show advanced controls in an accordion.

P1-3 "Software dimming" runs in the opposite direction to the sun icon. The slider shows a sun icon, but moving right makes the screen darker (0–75 %). Users read sun plus slider as brightness. Fix: offer one Brightness control per display, 0–100 %, where higher is brighter. The source (hardware DDC, native, software dimming, or hybrid) appears as a small tag. Dimming becomes an implementation detail of the low end of the same slider (Part 2, section 4).

P1-4 In dark mode, prominent buttons have white text on #5ED6C2, at 1.77:1 contrast. `.tint(accent)` combined with `.borderedProminent` on Keep, Save and Reconnect gives white labels on the light dark-mode teal. That fails WCAG AA (4.5:1). Fix: use a separate fill token for filled controls, `AccentFill` dark #1B7F74 (white text 4.84:1). Keep #5ED6C2 for text, icons and slider fills (Part 2, section 2).

P1-5 The layout map is a fixed dark-navy block in light mode. The `DisplayMap` colors are hard-coded (`Color(red:0.08…)`). In the light screenshot it is the heaviest element in the panel and draws attention away from the controls. Fix: adaptive map tokens (Part 2, section 2). In light mode, the unselected tile stroke must reach at least 3:1 against the map background (#6F8087 on #E6ECEE = 3.44:1).

P1-6 Settings is a pull-down menu of toggles, not a Settings window. Launch at Login and the shortcuts toggle are hidden in a footer menu, and the shortcuts (⌃⌥[ / ⌃⌥]) can only be found in a slider tooltip. There is no ⌘, shortcut. The roadmap (DDC options, presets, CLI, input labels) needs real space. Fix: add a SwiftUI `Settings` scene with a toolbar-style TabView (Part 2, section 10). The gear menu becomes: Settings… ⌘, / Reconnect All Displays / Refresh / Open Displays Settings… / Quit ⌘Q.

P1-7 The header spends about 64 pt on branding. A 36 pt app tile plus a 17 pt title repeats the menu bar icon the user just clicked. HIG menu bar extras (Control Center, Wi-Fi, Battery) have no app branding. Fix: use a 40 pt header with "Displays", a status line, Identify, and the gear menu. Use the space for Desk Setups.

P1-8 The mode picker is one flat list that mixes resolution, HiDPI and refresh rate ("1728 × 1117 HiDPI · 120 Hz"). On panels with many modes the list is very long, and it is hard to change the refresh rate alone. Fix: split it into two pop-up buttons, Resolution (logical size, with "Default" and "(HiDPI)" annotations; pixel size as secondary text) and Refresh (Hz values valid for the chosen resolution). Both changes still go through keep/revert.

P1-9 Arranging displays takes too many steps. Layout ▸ Reference Display ▸ pick, then Layout ▸ Place Beside X ▸ Left. Fix: make the map tiles draggable and snap to edges, with keep/revert. Keep the menu as the keyboard/VoiceOver path, rewritten as a single pop-up: "Position: [Left of ▾ Built-in Display]".

P1-10 The keyboard path is incomplete. Keep has no `.defaultAction`. The map's tile buttons are `accessibilityHidden`, which is fine because rows duplicate them, but mouse users and keyboard users then select displays differently. No shortcut reaches a specific display. Fix: Keep = Return, Revert = Esc on the HUD. In the panel, ⌘1…⌘9 focus display cards, ↑/↓ move between sliders, ←/→ adjust them by 5 % (Option for 1 %), and Space expands or collapses the card.

P1-11 The mirrored-display message is a dead end. "Adjust dimming and display mode on the mirror source." gives no link. Fix: show "Mirroring Built-in Display" and a [Show Source] button that expands the source card. Hardware brightness, contrast, volume and input stay available on a mirrored display, because DDC is per monitor, unlike mode.

P1-12 Software dimming level is not persisted. `dimming` is kept in memory, so after a relaunch or login every external display returns to full brightness. Users then dim again each morning. Persist per-display state keyed by display identity.

### P2 — polish

P2-1 Fixed `.system(size:)` fonts. Use macOS text styles (`.headline`, `.body`, `.subheadline`, `.caption`) so the app follows system text-size changes in macOS 14+ (Accessibility ▸ Display ▸ Text size covers some apps) and stays consistent with HIG.
P2-2 Light-mode section headers use `.secondary` (black 50 %) on the panel background, which measures 3.89:1 at 11 pt and is below AA for small text. Use 11 pt semibold with `secondaryLabelColor`, but on a card surface (#FFFFFF: 5.07:1), or bump to 12 pt. Never use `.tertiary` for informative text (1.88:1).
P2-3 Header subtitle "2 active" is ambiguous (active app? active input?). Use "2 displays · Desk" (count + active desk setup).
P2-4 Display numbers follow list order, which shifts when displays change. Persist a number per display identity, so the numbers shown by Identify stay stable.
P2-5 Identify overlay: 23 pt label on 84 % black. Add the display name and resolution, then fade it out after 2.5 s (it currently uses a fixed timer). Respect Reduce Transparency with a solid fill.
P2-6 The error notice uses `.orange.opacity(0.10)` with primary text. That's fine, but it has no recovery action. Add a contextual button (e.g. "Try Again", "Reconnect", "Open Displays Settings").
P2-7 In the light screenshot, `Rename` is an accent-colored borderless button on the same row as a gray section title. It reads as a link but looks like a header accessory. Move rename to the card's context menu and to a double-click on the name (inline TextField).
P2-8 The menu bar icon is static (`display`). It doesn't communicate count, pending confirmation, disconnected displays or errors (Part 2, section 7).
P2-9 Busy state: `ProgressView("Updating display connection…")` plus a disabled panel. Put the spinner inside the affected card or row so the rest of the panel stays readable.

---

## Part 2 — Redesign spec

### 1. Panel information architecture

Window: MenuBarExtra `.window`, width 380 pt (was 430; matches the density of Control Center modules while leaving room for sliders and values), max height 620 pt, internal ScrollView only for the display list. Background: system `.regularMaterial` (NSVisualEffectView `.popover`), outer radius per system.

Top to bottom:
1. Header — 40 pt. "Displays" (13 pt semibold) + status line (11 pt, secondary) on the left; trailing icon buttons Identify (`viewfinder`) and the gear menu (`gearshape`).
2. Pending-change banner (only while a preview is active). It replaces nothing and pushes content down.
3. Desk Setups strip — 12 pt label row + 28 pt chip row (horizontal scroll).
4. Layout map — 96 pt high, draggable tiles, ghost tiles for displays that are off the desktop.
5. Section "Displays" with a trailing "Link brightness" toggle (`link`).
6. Display cards — one per desktop display, in map order (left→right, top→bottom), main display first on ties. Accordion: one expanded at a time. The selected map tile corresponds to the expanded card.
7. Section "Off the Desktop" — displays disconnected by the app, or detected but not on the desktop (only when non-empty). Row: 1 pt dashed MapTileStroke border, radius 10, padding 8/12. Line 1: `display` 16 pt + name (13 semibold) + reason/meta ("On HDMI 1 · PS5 · since 9:41 PM"). Line 2, trailing: [Switch Back to <Mac input>] (bordered, only if input was switched by the app) and [Reconnect] (AccentFill, `arrow.clockwise`). Keeping the buttons on their own line stops long names being truncated.
   Layout map: the main display tile shows a 12 × 2 pt bar at top-left (the same cue System Settings uses for the menu bar); disconnected displays appear as dashed ghost tiles to the right of the arrangement, not selectable for layout.
   Desk Setups chip row scrolls horizontally, with a 12 % trailing fade mask when it overflows.
8. No footer. Quit lives in the gear menu (⌘Q still works while the panel is key).

Spacing (8 pt grid): panel padding 12 h / 10 v; section gap 12; card gap 8; card padding 10 v / 12 h; row gap inside card 8; label→control gap 6.

### 2. Design tokens

Use system semantic colors where they exist, and asset-catalog colors (Any/Dark) for the brand tokens. Hex values for the semantic colors are the approximations used in the mockup.

| Token (asset name) | Light | Dark | Use | Contrast check |
| --- | --- | --- | --- | --- |
| AccentText | #0A615A | #5ED6C2 | icons, tags, slider fill, selected text | 7.32:1 on #FFF · 7.23:1 on #323234 |
| AccentFill | #0A615A | #1B7F74 | filled buttons (Keep, Reconnect, Save) | white label 7.32:1 · 4.84:1 |
| AccentWash | #0A615A @ 10 % | #5ED6C2 @ 14 % | selected chip/card header, hardware tag bg | — |
| PanelBackground | material (≈ #F2F2F4) | material (≈ #252527) | panel | — |
| CardBackground | #FFFFFF | #323234 (white @ 7 % over material) | display cards, chips | — |
| CardStroke | #000000 @ 8 % | #FFFFFF @ 8 % | 0.5 pt hairline | — |
| LabelPrimary | labelColor (≈ #1D1D1F) | labelColor (≈ #F5F5F7) | names, values | 16.8:1 · 11.8:1 |
| LabelSecondary | secondaryLabelColor (≈ #6E6E73 on card) | ≈ #A1A1A6 | meta text, section titles (on card or 12 pt) | 5.07:1 · 4.97:1 |
| WarningText | #9A4A00 | #FFB340 | unsupported / warning copy | 5.59:1 on wash · 7.17:1 |
| WarningWash | #FF9500 @ 14 % | #FF9F0A @ 16 % | warning callout bg | — |
| Destructive | #C4161C | #FF6961 | Disconnect… text button, Quit Anyway | 6.04:1 · 4.54:1 |
| MapSurface | #E6ECEE | #16202A | layout map bg | — |
| MapGrid | #0A615A @ 6 % | #FFFFFF @ 5.5 % | 16 pt grid | — |
| MapTile | #FFFFFF | #26333F | unselected tile | — |
| MapTileStroke | #6F8087 | #5B6B78 | unselected tile 1 pt | 3.44:1 · 3.00:1 vs surface |
| MapTileSelected | #D5EFEB | #21524F | selected tile fill | — |
| MapTileSelectedStroke | #0A615A | #5ED6C2 | 2 pt | 6.13:1 · 9.32:1 |
| SliderTrack | #000000 @ 12 % | #FFFFFF @ 14 % | track (fill = AccentText) | fill/track 5.2:1 · 5.0:1 |
| HardwareLimitTick | LabelSecondary | LabelSecondary | hybrid-brightness boundary tick | 3.61:1 vs track |

Typography (SwiftUI text styles; macOS default sizes in brackets):
- Header title `.headline` [13 semibold]; status `.subheadline` [11].
- Section label `.font(.system(.subheadline, weight: .semibold))` [11 semibold], LabelSecondary, title case ("Displays", "Off the Desktop"), not all caps. (The all-caps labels in sketches below are for readability only.)
- Display name `.body.weight(.semibold)` [13]; meta `.subheadline` [11] `.monospacedDigit()`.
- Slider value `.subheadline.monospacedDigit()` [11], fixed width 36 pt trailing-aligned.
- Tags `.caption2.weight(.medium)` [10], 16 pt high, horizontal padding 6, radius 4.
- HUD title `.title3.weight(.semibold)` [15]; HUD countdown `.title.monospacedDigit()` [22].

Radii: panel = system; card 10; chip 14 (capsule); tag 4; map 10; tiles 6; HUD 14; buttons = system controlSize `.small` (panel) / `.regular` (HUD, alerts).

Motion (all become instant or opacity-only with Reduce Motion):
- Card expand/collapse: `.spring(response: 0.28, dampingFraction: 0.86)`; content fades in 0.15 s with 0.05 s delay.
- Hover wash on rows/chips: `.easeOut(duration: 0.12)`.
- Map tile selection: 0.16 s easeOut; drag snap: `.spring(response: 0.22, dampingFraction: 0.8)`.
- Pending banner in/out: 0.2 s easeOut, move from top + opacity.
- Countdown progress bar: linear over the full 15 s (no animation under Reduce Motion; numbers update each second).
- HUD appear: opacity 0→1 and scale 0.96→1.0, 0.18 s easeOut; dismiss 0.12 s.
- Menu bar icon while applying/probing: MenuBarExtra labels don't reliably run `.symbolEffect`, so pulse the status item opacity between 100 % and 50 % every 0.6 s (AppKit NSStatusItem if needed). Keep it static under Reduce Motion.
- Value OSD (hardware keys / shortcuts): appears 0.12 s, holds 1.2 s, fades 0.3 s.

### 3. Display card

Collapsed (≈ 84 pt):
```
[1]  LG UltraFine 27                      [USB-C ▾]  [⌄]
     2560 × 1440 · 60 Hz · Main
☀  ─────────────●──────────────  72 %  [ Hardware ]
```
- Slider row grid (every slider row in every card): leading icon column 16 pt · slider (flexible) · value 36 pt · trailing tag column 84 pt (empty but still reserved on contrast/volume rows). Gap 8. This keeps all tracks the same length and aligned within a card and across cards.
- Number badge 22 × 22, radius 6, `.caption.monospaced semibold`; colors: AccentWash/AccentText when expanded, primary @ 6 % / secondary otherwise. VoiceOver: hidden (number is spoken in the card label).
- Name: `.body semibold`, lineLimit 1, truncation middle (keeps model suffix). Double-click → inline TextField (rename); context menu: Rename…, Identify, Make Main, Copy Display Info, Disconnect….
- Meta line: "<logical W × H> · <Hz> · Main" / "Built-in" / "Mirroring <name>".
- Input pill (only when DDC input is readable or user-labeled): 20 pt high capsule, `cable.connector` 10 pt + label, pop-up menu.
- Expand button: `chevron.down` 11 pt semibold, 20 × 20 hit area 28 × 28, rotates 180° on expand.
- Brightness row: `sun.max` 13 pt (LabelSecondary), Slider (controlSize .small), value, source tag (section 4). A single leading icon is used instead of a sun.min/sun.max pair, so the track length matches the contrast and volume rows.
- Whole card: `accessibilityElement(children: .contain)`, label "<Name>, display <n>, <meta>".

Expanded adds (each row 24 pt, gap 8; hidden entirely if the capability is Unsupported, see section 5):
- Contrast — `circle.lefthalf.filled`; slider 0–100 (DDC VCP 0x12).
- Volume — `speaker.wave.2` (button; toggles mute; shows `speaker.slash` when muted) + slider (VCP 0x62, mute 0x8D).
- Input — label + pop-up: list of inputs from VCP 0x60 capabilities with user labels ("USB-C · This Mac", "HDMI 1 · PS5"). Current input checked. See section 6.
- Resolution — pop-up "2560 × 1440" (secondary text "Default", "HiDPI"); Refresh — pop-up "60 Hz". Same row, 50/50.
- Arrangement — `.small` bordered buttons: [Make Main] [Mirror ▾] [Position ▾]; disabled states have help text.
- Divider, then a trailing destructive text button "Disconnect…" with `minus.circle` (Destructive color) and leading secondary text "Hardware controls via DDC/CI" + `info.circle` (popover with capability table for this display: each VCP code, read/write status, last probe time, [Test Again]).

### 4. Brightness model (one slider, honest source labels)

| Source | When | Tag text (VoiceOver suffix) | Slider behavior |
| --- | --- | --- | --- |
| Native | built-in, Apple Studio/Pro Display XDR | "Native" | 0–100 % maps to backlight |
| Hardware | external with DDC VCP 0x10 read+write | "Hardware" | 0–100 % maps to monitor's brightness range |
| Hybrid | Hardware + "Dim below minimum" (Settings, default ON) | "Hardware + dimming" when value < 0-point | slider range shows a 1 pt × 8 pt tick (HardwareLimitTick) at 20 %; 20–100 % = hardware 0–100, 0–20 % = hardware 0 + overlay 0–75 % |
| Write-only | DDC write OK, readback fails | "Hardware · no readback" | slider starts at last-set value persisted per display; value label shows "~72 %" (tilde) |
| Software | no DDC response, DisplayLink, AirPlay, many TVs/docks | "Dimming" (warning color off; secondary) | 0–100 %, 100 % = no overlay, 0 % = 75 % overlay; tag has `info.circle` → explanation popover |

Tag: 16 pt capsule-rect, AccentWash bg + AccentText for Native/Hardware/Hybrid; primary @ 6 % bg + LabelSecondary for Software. Help (tooltip) and VoiceOver hint explain the source: "Brightness is simulated with a screen overlay. The monitor's backlight is unchanged."

"Link brightness" (header toggle): moves all displays together relative to their own range; the dragged slider is the source of truth; linked sliders show a 10 pt `link` glyph next to their value.

### 5. Capability states and unsupported/unavailable pattern

Per control (brightness, contrast, volume, mute, input, power) track one of:
- Checking — first probe after connect/wake: 12 pt `ProgressView` in place of the value, slider disabled, label "Checking…". Max 3 s, then resolve.
- Available — read + write.
- Write-only — see section 4.
- Busy — monitor asleep / in OSD / mid-switch: control disabled, help "The monitor isn't responding right now." Auto-retry on wake/hotplug.
- Unsupported — monitor/connection never answered for this VCP code: row is not shown in the card.
- Failed write — revert slider to last confirmed value with 0.2 s spring; inline 11 pt WarningText under the row for 4 s: "LG didn't accept the change." + [Try Again].

Card-level callout when ALL hardware controls are unsupported (shown once in the expanded card, collapsed into the "Dimming" tag info popover after the user clicks "Got It"):
```
⚠︎  Hardware controls aren't available for this display.
    The CalDigit TS4 dock doesn't pass DDC/CI. Brightness uses software dimming.
    [Test Again]   [Learn More]
```
- Icon `exclamationmark.triangle.fill` 13 pt, WarningText; bg WarningWash; radius 8; padding 10.
- Reason strings (pick the most specific detected): "connected through a DisplayLink adapter", "connected through a dock or adapter that doesn't pass DDC/CI", "this TV or projector doesn't support DDC/CI", "DDC/CI is turned off in the monitor's menu", "the built-in HDMI port on this Mac model blocks DDC (Apple silicon, some models)", "AirPlay and Sidecar displays don't support hardware controls".
- Learn More opens the Settings ▸ Displays ▸ <display> capability table with a "Try direct USB-C/DisplayPort" tip.

### 6. Input switching

- Pop-up lists inputs from the capabilities string (fallback: user-configurable list in Settings). Labels editable in Settings ▸ Displays ("HDMI 1" → "PS5").
- Switching away from the Mac on a display that is on the desktop shows a confirmation popover:
  Title: "Switch LG UltraFine to HDMI 1 · PS5?"
  Body: "This Mac will lose this screen until you switch back. Windows on it may be hard to reach."
  Choices (radio, default first): "Also remove it from the Mac desktop (windows move to Built-in Display)" · "Keep it on the desktop"
  Buttons: [Cancel] [Switch Input] (AccentFill, default).
  The first choice = input switch + soft disconnect (existing shared-HDMI workflow in one step).
- After switching away: the display appears in "Off the desktop" with "On HDMI 1 · PS5" and a [Switch Back] button (DDC input write back to the Mac's port, then reconnect). If the monitor stops answering DDC on an inactive input (common), the button shows "Switch Back (may need the monitor's buttons)" and the help explains the manual path.
- No confirmation for switching inputs on a display that is already off the desktop.

### 7. Menu bar icon states (template images, 16 pt, `.medium`)

| State | SF Symbol (availability verified, all ≤ macOS 14) | Accessibility label |
| --- | --- | --- |
| 1 display | `display` | "Mac Monitor Control" |
| 2+ displays | `display.2` | "Mac Monitor Control, 3 displays" |
| Change pending (keep/revert countdown) | `display.trianglebadge.exclamationmark` | "Display change pending, reverting in 12 seconds" |
| A display is disconnected by the app | custom symbol `display.badge.minus` (SF Symbols app: duplicate `display`, add `minus.circle.fill` badge at bottom-right, export as template); fallback `display.and.arrow.down` | "1 display disconnected" |
| Applying / probing DDC | current symbol with a 100 % ↔ 50 % opacity pulse every 0.6 s; static under Reduce Motion | "Applying display settings" |
| Error needing attention | `display.trianglebadge.exclamationmark` (same as pending; panel shows the error) | "Display problem, open for details" |

Rules: never color the template; at most one badge; pending wins over disconnected, which wins over error. Do not use `display.badge.exclamationmark` (macOS 27.2+ only).

### 8. Keep/revert flow (mode, refresh, arrangement, mirroring, preset apply)

1. User changes a setting → change applied `.forAppOnly` (unchanged).
2. In-panel banner (top, under header): AccentWash bg, radius 10, padding 10/12, two rows.
   - Row 1: title `.callout semibold` "Keep new resolution?" (verb matches the change: resolution / refresh rate / arrangement / mirroring / “Desk” setup). Detail `.subheadline` secondary: "Dell P2419H · 1920 × 1080 · 75 Hz".
   - Row 2: 3 pt progress bar (AccentText on SliderTrack, flexible width), draining linearly · "Reverts in 11 s" `.subheadline.monospacedDigit` · [Revert] (`.bordered`, Esc) · [Keep] (AccentFill, `.defaultAction`, Return).
   - While the banner is visible, other mutating controls are disabled, and the card footer says "Changes are locked until you keep or revert".
3. On-screen HUD on every active display (borderless NSPanel, `.screenSaver` level, `canBecomeKey`, `.ignoresCycle`), 340 × 168 pt, centered, radius 14, `.hudWindow` material (dark) regardless of appearance for legibility on unknown content:
   - `display.trianglebadge.exclamationmark` 22 pt, title "Keep these display settings?", countdown "12" `.title.monospacedDigit` with circular 28 pt ring, buttons [Revert  esc] [Keep  ↩︎].
   - Global: Return = Keep, Esc = Revert while the HUD is key; clicking outside does not dismiss.
   - VoiceOver: announce on appear (`NSAccessibility.post(.announcementRequested, priority: .high)`), then at 5 s left.
4. Timeout → revert, then a 3 s toast in the panel/HUD: "Reverted to 2560 × 1440 · 60 Hz."
5. Settings ▸ General ▸ "Revert unconfirmed changes after: 10 / 15 / 30 s" (default 15).

Disconnect confirmation (popover from the Disconnect… button, width 300):
- Title `.headline`: "Disconnect LG UltraFine from this Mac?"
- Body `.callout`: "The screen turns off for this Mac and its windows move to Built-in Display. The cable stays connected. Reconnect from this menu or with ⌃⌥⌘R."
- `[ ] Don't ask again` (Settings can restore it).
- Buttons: [Cancel] [Disconnect] — Disconnect uses Destructive tint, not default; Return = Cancel.

### 9. Desk Setups (presets)

Strip: chips 28 pt capsule, CardBackground, 0.5 pt CardStroke, padding 0/12, gap 6, `.callout medium`.
- Active (current state matches): AccentWash bg + AccentText + `checkmark` 10 pt.
- Modified (matched preset, then something changed): 6 pt dot after the name in AccentText; tooltip "Changed since applied".
- Unavailable (a required display is missing): 50 % opacity, help "Needs Dell P2419H".
- Last chip: `plus` "Save…" with dashed 1 pt stroke → popover: name field, checklist of what to include (Layout & main display · Resolution & refresh · Brightness · Contrast · Volume · Input · Connected/disconnected), "Apply automatically when these displays connect", [Cancel] [Save].
- Click applies: hardware-only changes (brightness, contrast, volume) apply immediately; topology/mode parts go through keep/revert with title "Keep “Desk” setup?" and the banner lists failures: "2 of 3 changes applied — Dell P2419H input couldn't be changed."
- Ambiguous identical monitors → sheet "Which screen is ‘Left Dell’?" with Identify numbers.
- Right-click: Apply, Update with Current Settings, Rename…, Assign Shortcut…, Copy CLI Command, Delete….
- Automation: App Intents "Apply Desk Setup", "Set Display Brightness", "Switch Display Input", "Disconnect / Reconnect Display"; CLI `mmc apply "Desk"`, `mmc brightness "LG" 60`, `mmc input "LG" hdmi1`; URL `macmonitorcontrol://apply?setup=Desk`.

### 10. Settings window (`Settings` scene, ⌘,), 640 × 460 pt, toolbar tabs

- General (`gearshape`): Launch at login · Show brightness OSD · Revert timer · Confirm before disconnecting · Confirm before switching inputs · Menu bar icon: Show display count badge.
- Displays (`display.2`): sidebar list (incl. remembered/disconnected displays) → detail: Name, number, Brightness source (Automatic / Hardware / Software / Hybrid), min/max hardware brightness clamps, "Dim below hardware minimum", Input labels table, Capability table (VCP code, Read, Write, Last result, [Test Again]), Forget Display.
- Desk Setups (`square.stack`): list + editor, auto-apply rules, shortcut recorder.
- Keyboard (`keyboard`): Brightness keys control: Display under pointer / Main display / All displays · Shortcut recorders (Brightness ±, Reconnect All, each preset) · Use media keys for external displays (requires Accessibility, see section 11).
- Automation (`terminal`): Install `mmc` command-line tool… · Shortcuts actions list · URL scheme toggle.
- Advanced (`slider.horizontal.3`): DDC write delay, Probe on wake, Diagnostics log (local), Export Report… (serials redacted), "Uses undocumented macOS APIs" disclosure with the list from section 12.

### 11. First run and permissions

First panel open shows a 3-step welcome card in place of the Desk Setups strip (dismissible, never modal):
1. "Here are your displays" — map + cards visible underneath; [Next].
2. "Checking hardware controls…" — per display: `checkmark.circle.fill` (AccentText) Brightness · Contrast · Volume · Input, or `xmark.circle` (secondary) with reason; total ≤ 3 s per display; [Next].
3. "Make it yours" — toggles: Launch at login, Use brightness keys for external displays; [Done].

Permission pattern: ask only when the user enables the feature that needs it (media-key interception = Accessibility/Input Monitoring; Carbon hot keys need none). Inline row: `hand.raised` + "Needs Accessibility permission to read brightness keys." [Open System Settings]. Re-check on `NSApplication.didBecomeActiveNotification`; show `checkmark.circle.fill` "Allowed" once granted. Never block the panel.

### 12. Undocumented / private API dependency map (owner approved; Developer ID + notarization)

| Feature | API | Status | Unavailable state if it breaks |
| --- | --- | --- | --- |
| Disconnect / reconnect | SkyLight `CGSConfigureDisplayEnabled`, `CGSGetDisplayList` (dlsym) | PRIVATE (existing) | Disconnect… hidden; "Off the desktop" still lists persisted displays with "Unplug and replug the cable to reconnect." |
| DDC on Apple silicon | IOKit `IOAVServiceCreateWithService`, `IOAVServiceReadI2C` / `WriteI2C` | PRIVATE SPI | Hardware tag → Software; callout reason "Hardware controls aren't available on this macOS version." |
| DDC on Intel | IOKit `IOFBCopyI2CInterfaceForBus`, `IOI2CSendRequest` | Public but deprecated | same |
| Native brightness (built-in, Apple displays) | `DisplayServices` `DisplayServicesSetBrightness/GetBrightness` | PRIVATE | Native slider replaced by "Use the keyboard brightness keys" note + dimming |
| Adaptive brightness from ambient light | `IOHIDEventSystemClient` ambient light sensor events, or follow built-in brightness via DisplayServices | PRIVATE | Adaptive option disabled with reason |
| Input switching, volume, contrast, power | DDC VCP 0x60 / 0x62 / 0x8D / 0x12 / 0xD6 over the paths above | Private on Apple silicon | per-control Unsupported |
| Brightness OSD | custom NSPanel (recommended) vs `OSDUIHelper` | Use PUBLIC custom panel | — |
| Media-key capture | `CGEventTap` / `NSEvent` systemDefined | Public, needs Accessibility | feature off + permission row |
| Mode, refresh, arrangement, mirroring | Quartz Display Services | Public | — |
| Software dimming | overlay windows (public); optional gamma `CGSetDisplayTransferByTable` (public) | Public | — |
| Shortcuts, CLI, URL scheme, login item | App Intents, ServiceManagement | Public | — |

UI rule: every PRIVATE-backed control resolves to an explained Unsupported state rather than an error. Diagnostics shows which API path served each control.

---

## Part 3 — Handoff checklist for MacDevs (in order)

1. P0-2 persistence + quit guard + Reconnect All (smallest code, biggest safety win).
2. P0-1 on-screen keep/revert HUD + Return/Esc; banner progress bar.
3. P0-3 disconnect popover + Off-the-desktop section + menu bar icon states.
4. Card-based panel with always-visible brightness; tokens from section 2 (fixes P1-4, P1-5).
5. DDC service layer with per-control capability states (section 5) → Hardware / Hybrid brightness, contrast, volume, input.
6. Settings scene; move toggles out of the gear menu.
7. Desk Setups + App Intents/CLI.
8. Draggable map, adaptive brightness.

Acceptance checks: dark-mode filled button labels ≥ 4.5:1; every card readable/operable with Full Keyboard Access and VoiceOver; disconnect → ⌘Q → relaunch still shows Reconnect; mode change to an out-of-range mode recovers by Esc on another display or by timer.
