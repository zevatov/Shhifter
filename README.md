<p align="center">
  <img src="docs/shhifter-icon.png" alt="Shhifter Icon" width="112" />
</p>

<h1 align="center">Shhifter (Minimal Fork)</h1>

<p align="center">
  A lightweight, native per-app volume mixer for macOS 26+ built with Swift, SwiftUI Liquid Glass, and Core Audio Process Taps — stripped down to stay minimal and keep the native macOS volume HUD untouched.
</p>

<p align="center">
  <a href="https://github.com/zevatov/Shhifter/actions/workflows/ci.yml"><img src="https://github.com/zevatov/Shhifter/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-black?style=flat-square&logo=apple" alt="macOS 26+" />
  <img src="https://img.shields.io/badge/Swift-6.2-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6.2" />
  <img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square&logo=open-source-initiative&logoColor=white" alt="MIT License" />
</p>

> Minimal fork of [nemoyworks/Shhifter](https://github.com/nemoyworks/Shhifter) based on `v1.0.1` (current fork release: **`v1.0.2`**).
>
> **Differences from upstream:**
> - **CoreAudio energy & sleep fix (`v1.0.2`):** stops idle `ProcessTapSession`s after a 6-second grace window when an app stops outputting audio (releasing `coreaudiod`'s `PreventUserIdleSystemSleep` assertion and dropping idle `coreaudiod` CPU from ~10–12% back to ~0%), tears down all taps on `willSleepNotification` and restores only actively playing apps on `didWakeNotification`, adds event-driven CoreAudio listeners (`kAudioProcessPropertyIsRunning` + `kAudioDevicePropertyDeviceIsRunningSomewhere`) with 3-tier adaptive polling (`1.5s` open / `3.0s` tapped background / `8.0s` idle), caches app icons lazily with zero offscreen UI redraws when the panel is closed, and vectorizes steady-state gain scaling with Accelerate `vDSP_vsmul`.
> - Removed the custom Volume HUD (`VolumeHUDWindow`) so hardware volume keys always use the native macOS HUD with no overlap.
> - Removed `CGEventTap` media-key interception (`MediaKeyInterceptor`) and the Accessibility prompt banner — **no Accessibility / System & App Protection Override permission is ever requested**.
> - Kept purely as a clean, minimal per-app volume mixer + output switcher (no EQ, auto-ducking, or extra controls).
> - `build_app.sh` supports passing `SIGN_IDENTITY` via environment variable.

<br />

| Mixer | Output Switcher | Live Demo |
| :---: | :---: | :---: |
| <img src="docs/shhifter-compact.png" alt="Shhifter Compact Mixer" width="260" /> | <img src="docs/shhifter-expanded.png" alt="Shhifter Expanded Output Drawer" width="260" /> | <img src="docs/shhifter-demo.gif" alt="Shhifter Demo" width="260" /> |

## Features

- **Per-app volume & mute** — Adjust or mute individual apps without installing any virtual audio driver or HAL plugin (automatically groups browser/Electron helper processes under one slider).
- **Scroll-to-adjust** — Scroll with a trackpad or mouse wheel over any card or the menu bar icon to smoothly adjust volume.
- **Native Liquid Glass UI** — Floating Control Center–style cards using Apple's native SwiftUI Liquid Glass. No Screen Recording permission required.
- **Expandable Sound & Output card** — Switch output devices smoothly inline, just like macOS Control Center.
- **Dynamic menu bar icon** — Smoothly transitions between volume levels, mute, and headphones.
- **Global shortcut** — Open the mixer from anywhere with `⌃⌥⌘M`.
- **Launch at Login** — Available directly from the menu bar right-click menu.

## Requirements

- macOS 26.0 or later (Apple Silicon)
- Xcode / Swift 6.2+

## Permissions

- **System Audio Recording Only** *(required for per-app volume)* — Used exclusively by Apple's `CoreAudio` Process Taps API (`AudioHardwareCreateProcessTap`) to scale or mute audio for individual apps.
- **No Screen Recording** and **no Accessibility / System & App Protection Override** permissions are requested or used.

## Build from Source

```bash
./build_app.sh
open build/Shhifter.app
```

To sign with your local Apple Development certificate (keeps System Audio Recording permission intact across rebuilds):

```bash
SIGN_IDENTITY="<SHA-1 or identity name>" ./build_app.sh
```

The layered app icon source lives in `Resources/Shhifter.icon` and can be opened directly in Apple's **Icon Composer**.

## License

MIT © [nemoyworks](https://github.com/nemoyworks)
