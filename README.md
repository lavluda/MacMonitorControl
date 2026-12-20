# MacMonitorControl

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-147EFB?style=flat-square&logo=apple&logoColor=white)](#requirements)
[![Build from source](https://img.shields.io/badge/Xcode-Build_from_source-1575F9?style=flat-square&logo=xcode&logoColor=white)](#build-and-run)
[![License MIT](https://img.shields.io/badge/License-MIT-2EA44F?style=flat-square)](LICENSE)

**Manage your displays from the macOS menu bar.** Arrange, mirror, or dim your screens, and disconnect a shared HDMI monitor while using its other input. Reconnect it without unplugging the cable.

[Screenshots](#screenshots) · [Features](#features) · [Build and run](#build-and-run)

## Screenshots

| External monitor controls · Light mode | Desktop arrangement · Dark mode |
| --- | --- |
| <img src="docs/screenshots/display-controls.png" width="370" alt="External monitor selected with resolution, speaker volume, layout, and disconnect controls"> | <img src="docs/screenshots/display-arrangement-dark.png" width="370" alt="Two displays in Extend mode with the built-in display selected in the desktop map"> |

See the [Reconnect panel](docs/screenshots/shared-display-dark.png) for the shared-monitor workflow.

## Features

- Identify and rename displays, then drag them in the desktop map to rearrange them.
- Change available resolutions, scaling and refresh rates, arrange displays, set the main display, and mirror screens.
- Switch all connected screens between **Extend** and **Mirror** from **Screen mode**.
- Choose **Open Picture in Picture** on a display to view it in a floating window. macOS requires Screen Recording permission for the preview. It stays local and stops when you close the preview.
- Save named layouts for the same set of monitors. Layouts restore arrangement, the main display, mirroring, and available resolution and refresh settings for independent displays. Older presets still restore layout settings.
- Assign a layout under **Saved Layouts → Layout Shortcut** to preview it from anywhere with **⌃⌥⌘L**. Open the menu bar panel within 15 seconds to choose **Keep** or **Revert**.
- Adjust software dimming per display or use optional global dimming shortcuts.
- Use **Hardware brightness** on supported external monitors to adjust their brightness over DDC/CI. **Software dimming** controls a separate screen overlay.
- Adjust **Hardware contrast** on external monitors that report contrast over DDC/CI.
- Choose **Monitor input** on a supported external display to switch to an input it advertises over DDC/CI. Keep another Mac display active and use the monitor’s own input menu to return to the Mac if the old input stops responding.
- When switching to a different input, enable **Move Mac windows off this display** to disconnect it from the Mac desktop after the monitor confirms the switch. To return after a disconnect, select the Mac’s input using the monitor’s controls, then click **Reconnect**.
- Set an external monitor’s **Speaker volume** and mute over the display cable (DDC/CI), for HDMI audio where the macOS volume slider is unavailable. Turn on **Volume Keys Adjust Monitor Speakers** in Settings to use the volume keys while that monitor plays audio; this needs Accessibility access and stays off while MonitorControl is running.
- Enable **Reconnect Shortcut** in Settings to reconnect available displays with **⌃⌥⌘R**.
- Use **Settings → Keep Mac Awake** to prevent idle system sleep while a chosen external display is connected. The Mac releases the request when the display disconnects or the app quits. Display sleep and manual system sleep remain available.
- Disconnect and reconnect an external display while another desktop display is active. Switch inputs using the monitor’s controls.
- Use **Settings → Copy Display Diagnostics** to share what macOS reports about your displays. The report omits serial numbers, display UUIDs, and custom names.

Display mode and layout changes revert after 15 seconds unless you choose **Keep**. If you lose the picture during a preview, wait for the timer. Disconnect and DDC/CI controls use undocumented macOS APIs and can vary by OS version, monitor, and connection. Hardware brightness and speaker volume need an Apple silicon Mac and a monitor with DDC/CI turned on. The Mac App Store requires public APIs. [Apple App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/#software-requirements)

## Requirements

- macOS 14 or later is the deployment target.
- Xcode 27.2 was used for the verified build. The project builds for Apple silicon and Intel.
- Runtime testing used an Apple silicon Mac on macOS 27.2.1. Disconnect and reconnect were also verified on a shared HDMI display. Intel runtime and older macOS versions still need testing.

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

Display identifiers, aliases, and app preferences are used locally. The app has no telemetry or network client.

## Roadmap

| Phase | Features | What to verify |
| --- | --- | --- |
| 1 · Display preview | Display picture-in-picture is implemented. Next are window capture, cropping, and rotation. | Screen Recording permission, closing the preview, display removal, and avoiding a recursive preview. |
| 2 · Multi-display workflows | Named display groups, linked hardware brightness and software dimming, and shortcuts for groups and presets. | Distinct display identities across wake and hot-plug, mixed DDC support, and rollback for layout changes. |
| 3 · Color and automation | Color profile selection and favorites, reversible image adjustments, Shortcuts actions, and local scripting. | Profile switching and recovery, permission prompts, and clear errors for unsupported settings. |
| 4 · Advanced modes | Prototype flexible HiDPI, configurable virtual displays, HDR/XDR controls, and display overrides. | Check API availability per macOS version, safe rollback, and hardware support before shipping. Review any new undocumented API dependency first. |

Hardware validation continues across reconnect, input switching, USB-C and dock paths. See the [BetterDisplay free and Pro comparison](https://betterdisplay.pro/guide/licensing/free-and-pro-features/) for the feature reference.

## Contributing

See the [contributor guide](AGENTS.md) for code and hardware testing guidelines.

The [feature research](reports/Mac%20display%20utility%20features.md) describes the project’s early design and product comparisons.

## License

[MIT](LICENSE) © 2026 WorkForFun.
