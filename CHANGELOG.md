# Changelog

All notable changes to this minimal fork of **Shhifter** are documented in this file.
Versioning follows [Semantic Versioning](https://semver.org/).

## [1.0.2] - 2026-12-31 (Build 3)

### Fixed & Optimized (CoreAudio Energy & Sleep)
- **Idle Process Tap Teardown (`AudioMixerEngine.swift`):** Added a 6-second idle grace timer after an app's `kAudioProcessPropertyIsRunningOutput` transitions to `false`, calling `stopTap(for:)` while preserving the user's saved volume/mute slider and `appStreams` row. Releasing idle taps lets `coreaudiod` drop its `PreventUserIdleSystemSleep` assertion and return to ~0% CPU during silence.
- **No Tap-on-Silence:** `syncTapState(for:)` no longer starts a new `ProcessTapSession` while an app is silent; saved volume/mute is applied automatically as soon as output resumes. Also handles automatic tap migration when the default output device changes externally.
- **macOS Sleep / Wake Lifecycle (`AudioMixerEngine.swift`):** Stops all active taps and pauses polling on `NSWorkspace.willSleepNotification`; refreshes and restores taps only for actively playing apps on `NSWorkspace.didWakeNotification` (with a 0.8s follow-up refresh for audio hardware settling).
- **Event-Driven Process Tracking & Adaptive Polling (`AudioMixerEngine.swift`, `LiquidMixerApp.swift`, `AudioModels.swift`):** Subscribes to `kAudioProcessPropertyIsRunning` / `kAudioProcessPropertyIsRunningOutput` on tracked CoreAudio process objects and `kAudioDevicePropertyDeviceIsRunningSomewhere` on the default output device with leading-edge coalescing (0 ms first reaction, 50 ms burst coalesce), switches fallback polling across three tiers (`1.5s` panel visible / `3.0s` active tap in background / `8.0s` with `2.0s` tolerance otherwise), caches app icons lazily per canonical bundle ID, and suppresses offscreen SwiftUI `appStreams` redraws while the mixer panel is closed.
- **SIMD Gain Scaling (`ProcessTapSession.swift`, `Package.swift`):** Replaced the steady-state scalar Swift multiplication loop in the real-time IOProc with Accelerate `vDSP_vsmul`.

## [1.0.1-fork] - 2026-12-31 (Build 2)

### Changed
- Minimal HUD-free fork based on upstream `nemoyworks/Shhifter` `v1.0.1`: removed `VolumeHUDWindow`, `MediaKeyInterceptor`, and Accessibility permission prompts; added `SIGN_IDENTITY` environment variable support in `build_app.sh`.
