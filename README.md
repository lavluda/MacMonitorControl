<div align="center">

<img src="Sources/MacMonitorControl/Assets.xcassets/AppIcon.appiconset/icon_128x128.png" width="96" alt="MacMonitorControl icon">

# MacMonitorControl

**Manage your Mac displays from the menu bar.**

[![Release](https://img.shields.io/github/v/release/lavluda/MacMonitorControl?sort=semver)](https://github.com/lavluda/MacMonitorControl/releases/latest)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-147EFB?logo=apple&logoColor=white)](#requirements)
[![Build from source](https://img.shields.io/badge/Xcode-build_from_source-1575F9?logo=xcode&logoColor=white)](#build-and-run)
[![License](https://img.shields.io/github/license/lavluda/MacMonitorControl)](https://github.com/lavluda/MacMonitorControl/blob/main/LICENSE)
[![Open issues](https://img.shields.io/github/issues/lavluda/MacMonitorControl)](https://github.com/lavluda/MacMonitorControl/issues)

[Screenshots](#screenshots) · [Features](#features) · [Requirements](#requirements) · [Build and run](#build-and-run) · [Roadmap](#roadmap) · [Contributing](#contributing)

</div>

Share a monitor between computers, restore a desk setup with a shortcut, or keep a display or window in view while you work.

## Highlights

- **Switch a shared monitor and bring your Mac windows back.** Choose another input over DDC/CI and use **Switch & Disconnect** to remove the monitor from the Mac desktop once the switch is confirmed. macOS can then move its windows to the remaining displays.
- **Picture-in-picture for any available display or window.** Open a floating preview, crop any edge, and rotate it in 90° steps.
- **Restore your desk setup with one shortcut.** Save a layout with resolution, scaling, refresh rate, arrangement, and mirroring. Assign **⌃⌥⌘L** to preview your chosen layout from anywhere.
- **Adjust the monitor itself.** Set hardware brightness, contrast, and speaker volume on supported external displays. A separate software dimming control darkens the image with an overlay.

## Screenshots

| External monitor controls · Light mode | Desktop arrangement · Dark mode |
| --- | --- |
| <img src="docs/screenshots/display-controls.png" width="370" alt="External monitor selected with resolution, speaker volume, layout, and disconnect controls"> | <img src="docs/screenshots/display-arrangement-dark.png" width="370" alt="Two displays in Extend mode with the built-in display selected in the desktop map"> |

See the [Reconnect panel](docs/screenshots/shared-display-dark.png) for the shared-monitor workflow.

## Features

### Shared monitors

- Switch between the inputs reported by a supported monitor over DDC/CI. Keep another Mac display active during the switch.
- Enable **Move Mac windows off this display** before switching to a different input to use **Switch & Disconnect**. To return after a disconnect, select the Mac’s input using the monitor’s own controls, then click **Reconnect** in the app.
- Disconnect and reconnect a display directly from the menu, or enable the global **Reconnect Shortcut** (**⌃⌥⌘R**).
- Use **Settings → Copy Display Diagnostics** to share connection and registration details with serial numbers, display UUIDs, and names omitted.

### Picture-in-picture

- Select **Preview Display** or **Choose Window…** for a floating live preview. Use **Crop** to adjust each edge, **Rotate Left** or **Rotate Right** to turn it, and **Reset** to restore the full view.
- The preview requires Screen Recording permission. It shows video locally and ends when you close it.

### Layouts and display modes

- Identify and rename displays, drag them in the desktop map, set the main display, and switch between **Extend** and **Mirror**.
- Choose resolutions, scaling, and refresh rates that macOS offers. Save them with a named layout for the same set of displays.
- Use **HiDPI Scaling** to browse macOS-reported HiDPI sizes from **Larger Text** to **More Space**. The panel shows the logical size, backing pixels, and refresh rate before you preview. The prototype uses modes already exposed by macOS.
- Assign a preset under **Saved Layouts → Layout Shortcut**. Layout and mode previews revert after 15 seconds unless you click **Keep**.

### Hardware and software controls

- Set **Hardware brightness**, **Hardware contrast**, and **Speaker volume** or mute on supported external monitors.
- Adjust **Software dimming** per display or enable the global dimming shortcuts (**⌃⌥[** and **⌃⌥]**).
- Enable **Volume Keys Adjust Monitor Speakers** to control a compatible monitor while it plays audio. This requires Accessibility permission. The app yields the keys while MonitorControl is running.
- Set **Keep Mac Awake** for a chosen external display to prevent idle system sleep while the display is connected. Enable **Launch at Login** to make the app available when you sign in.

### Color profiles

- Choose **Load Profiles** for an independent display, then select an installed ICC display profile from **Color profile**. Use **Factory Default** to remove a custom profile and return to the display’s default.
- Choose **Favorite Current Profile** to keep a profile near the top of the menu for that display.
- Open **Image Adjustments** for temporary software contrast and warmth. **Reset Image Adjustments** restores the original settings. The app also restores them on normal quit and before applying another color profile.

### Display groups

- In **Settings → Display Groups**, create a named group, choose its members, then select it to show the linked controls in the panel. Group membership follows displays across reconnects. A disconnected display rejoins the controls when it returns.
- **Group hardware brightness** sets the same percentage of each supported monitor’s own brightness range. **Group software dimming** applies one overlay level to the group’s active desktop displays.
- Enable **Group Shortcuts** to adjust the selected group. Use **⌃⌥⌘← / →** for brightness and **⌃⌥⌘↓ / ↑** for dimming.

### macOS Shortcuts

- In the Shortcuts editor, search for **MacMonitorControl** to add **Reconnect Displays**, **Preview Saved Display Layout**, or **Set Display Group Dimming**.
- A saved layout action starts a temporary preview. Open the menu bar panel and click **Keep** within 15 seconds to save it.

### Local scripting

Launch MacMonitorControl, then run the bundled script from the repository. macOS may ask you to allow your terminal to control MacMonitorControl under **Privacy & Security → Automation**.

```sh
./scripts/macmonitorcontrol list-layouts
./scripts/macmonitorcontrol list-groups
./scripts/macmonitorcontrol preview-layout "Desk"
./scripts/macmonitorcontrol dim-group "Evening" 25
./scripts/macmonitorcontrol reconnect
```

The list commands produce JSON, and actions accept the displayed name or the listed UUID. Layout previews still require **Keep** within 15 seconds. Invalid commands and failed actions return a nonzero exit status. The script sends local Apple Events to the running app.

## Requirements

- **macOS 14 or later** is the deployment target. Xcode 27.3 was used for the latest verified build.
- **DDC/CI controls** require an Apple silicon Mac, a compatible connection, and DDC/CI enabled on the monitor. Supported controls vary by monitor and connection. Disconnect and DDC/CI rely on undocumented macOS APIs.
- **Hardware verification** included a MacBook Pro with M4 Pro on macOS 27.3 and a ViewSonic VX3276-QHD over HDMI. Intel runtime, older macOS releases, USB-C, and dock paths still need broader testing.

## Build and run

MacMonitorControl is distributed as source. Build the app locally in Xcode.

1. Open `MacMonitorControl.xcodeproj` in Xcode.
2. Select the **MacMonitorControl** scheme and run it.
3. Click the display icon in the macOS menu bar.

To build and test from the project directory:

```sh
xcodebuild -project MacMonitorControl.xcodeproj -scheme MacMonitorControl -destination 'platform=macOS' build
xcodebuild -project MacMonitorControl.xcodeproj -scheme MacMonitorControl -destination 'platform=macOS' test
```

When building from an exFAT drive, keep Xcode’s derived data on an APFS volume. macOS metadata files written to exFAT can interfere with signing.

## Privacy

Display identifiers, aliases, and app preferences stay local. Picture-in-picture renders frames locally without saving a recording. The app has no telemetry or network client.

## Roadmap

| Phase | Features | What to verify |
| --- | --- | --- |
| 1 · Display preview | Display and window picture-in-picture, edge cropping, and quarter-turn rotation are implemented. | Screen Recording permission, closing the preview, display removal, and avoiding a recursive preview. |
| 2 · Multi-display workflows | Named display groups, linked brightness and dimming, and shortcuts for the selected group are implemented. | Continue testing mixed DDC support, identical displays, wake, and hot-plug. |
| 3 · Color and automation | Color profiles, favorites, reversible image adjustments, Shortcuts actions, and local scripting are implemented. | Profile switching and recovery across displays, permission prompts, and clear errors for unsupported settings. |
| 4 · Advanced modes | Public-API HiDPI scaling prototype is available. Custom HiDPI modes, configurable virtual displays, HDR/XDR controls, and display overrides are still planned. | Check API availability per macOS version, safe rollback, and hardware support before shipping. Review any new undocumented API dependency first. |

Hardware validation continues across reconnect, input switching, USB-C and dock paths. See the [BetterDisplay free and Pro comparison](https://betterdisplay.pro/guide/licensing/free-and-pro-features/) for the feature reference.

## Contributing

Bug reports and pull requests are welcome. See the [contributor guide](AGENTS.md) for code and hardware testing guidelines.

The [feature research](reports/Mac%20display%20utility%20features.md) describes the project’s early design and product comparisons.

## License

[MIT](LICENSE) © 2026 WorkForFun.
