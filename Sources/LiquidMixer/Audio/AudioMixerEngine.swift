import AppKit
import AudioToolbox
import CoreAudio
import Foundation
import Observation

@Observable
@MainActor
final class AudioMixerEngine {
    static let shared = AudioMixerEngine()

    private(set) var usesHeadphones = false
    private(set) var menuBarSymbol = "speaker.slash.fill"
    var onMenuBarSymbolChange: ((String) -> Void)?
    var outputDevices: [AudioOutputDevice] = []
    var defaultOutputDevice: AudioOutputDevice? {
        didSet {
            let symbol = defaultOutputDevice?.menuBarSymbol(usesHeadphones: usesHeadphones) ?? "speaker.slash.fill"
            if symbol != menuBarSymbol {
                menuBarSymbol = symbol
                onMenuBarSymbolChange?(symbol)
            }
        }
    }
    var appStreams: [AppAudioStream] = []
    var audioCapturePermissionDenied = false
    var lastErrorMessage: String?

    /// Fired when external hardware volume keys or another app changes the default output volume/mute.
    var onExternalVolumeChange: ((AudioOutputDevice) -> Void)?

    @ObservationIgnored private var trackedStreams: [AppAudioStream] = []
    @ObservationIgnored private var iconCache: [String: NSImage] = [:]
    @ObservationIgnored private lazy var fallbackAppIcon: NSImage? = NSImage(
        systemSymbolName: "app.fill",
        accessibilityDescription: nil
    )
    private var tapSessions: [String: ProcessTapSession] = [:]
    private var idleTapTasks: [String: Task<Void, Never>] = [:]
    private var savedVolumes: [String: Float] = [:]
    private var savedMutes: [String: Bool] = [:]
    private var listenerBlocks: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var processListeners: [AudioObjectID: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)]] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []
    private var observedDeviceID: AudioObjectID = kAudioObjectUnknown
    private var deviceListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var pollTimer: Timer?
    private var currentPollInterval: TimeInterval?
    private var isPanelVisible = false
    private var isSystemSleeping = false
    private var isRefreshScheduled = false
    private var hasPendingRefresh = false
    private var coalescedRefreshTask: Task<Void, Never>?
    private var wakeRefreshTask: Task<Void, Never>?
    private var suppressExternalVolumeHUDUntil: Date = .distantPast

    private let volumeDefaultsKey = "LiquidMixer.SavedAppVolumes"
    private let muteDefaultsKey = "LiquidMixer.SavedAppMutes"

    enum TapLifecycleAction: Equatable, Sendable {
        case none
        case startOrRebuildTap
        case stopImmediately
        case scheduleIdleGraceStop
    }

    struct PollSchedule: Equatable, Sendable {
        let interval: TimeInterval
        let tolerance: TimeInterval
    }

    nonisolated static let idleTapGraceSeconds: Double = 6.0
    nonisolated static let idleTapGraceToleranceSeconds: Double = 0.5
    nonisolated static let activePollInterval: TimeInterval = 1.5
    nonisolated static let activePollTolerance: TimeInterval = 0.25
    nonisolated static let tappedBackgroundPollInterval: TimeInterval = 3.0
    nonisolated static let tappedBackgroundPollTolerance: TimeInterval = 0.5
    nonisolated static let idlePollInterval: TimeInterval = 8.0
    nonisolated static let idlePollTolerance: TimeInterval = 2.0
    private static let processRefreshCoalesceMs: Int = 50
    private static let wakeFollowUpRefreshMs: Int = 800

    nonisolated static func wantsCustomGain(volume: Float, isMuted: Bool) -> Bool {
        isMuted || volume < 0.999
    }

    nonisolated static func desiredPollSchedule(
        isSystemSleeping: Bool,
        isPanelVisible: Bool,
        hasActiveTaps: Bool
    ) -> PollSchedule? {
        if isSystemSleeping {
            return nil
        } else if isPanelVisible {
            return PollSchedule(interval: activePollInterval, tolerance: activePollTolerance)
        } else if hasActiveTaps {
            return PollSchedule(interval: tappedBackgroundPollInterval, tolerance: tappedBackgroundPollTolerance)
        } else {
            return PollSchedule(interval: idlePollInterval, tolerance: idlePollTolerance)
        }
    }

    nonisolated static func tapLifecycleAction(
        isRunningOutput: Bool,
        wantsCustomGain: Bool,
        hasActiveTap: Bool,
        needsTapRebuild: Bool
    ) -> TapLifecycleAction {
        if isRunningOutput {
            if wantsCustomGain {
                return (!hasActiveTap || needsTapRebuild) ? .startOrRebuildTap : .none
            }
            return hasActiveTap ? .stopImmediately : .none
        } else if hasActiveTap {
            return wantsCustomGain ? .scheduleIdleGraceStop : .stopImmediately
        }
        return .none
    }

    private init() {
        loadPersistedAppStates()
        refreshAll()
        installSystemListeners()
        installWorkspaceObservers()
        updatePollingSchedule()
    }

    func setPanelVisible(_ visible: Bool) {
        guard isPanelVisible != visible else { return }
        isPanelVisible = visible
        if visible {
            publishStreamsIfNeeded()
        }
        updatePollingSchedule()
    }

    func refreshAll() {
        guard !isSystemSleeping else { return }
        refreshOutputDevices()
        refreshAppStreams()
    }

    // MARK: - Output Device Control

    func setMasterVolume(_ volume: Float) {
        guard let device = defaultOutputDevice else { return }
        let clamped = max(0, min(1, volume))
        suppressExternalVolumeHUDUntil = Date().addingTimeInterval(0.35)
        CoreAudioHelpers.setVirtualMainVolume(clamped, for: device.id)

        if clamped > 0.001 && device.isMuted {
            CoreAudioHelpers.setMute(false, for: device.id)
        }
        updateLocalDefaultDevice(volume: clamped, isMuted: clamped <= 0.001 ? device.isMuted : false)
    }

    func toggleMasterMute() {
        guard let device = defaultOutputDevice else { return }
        let nextMuted = !device.isMuted
        suppressExternalVolumeHUDUntil = Date().addingTimeInterval(0.35)
        CoreAudioHelpers.setMute(nextMuted, for: device.id)
        updateLocalDefaultDevice(volume: device.volume, isMuted: nextMuted)
    }

    func stepMasterVolume(delta: Float) {
        guard let device = defaultOutputDevice else { return }
        let next = max(0, min(1, device.volume + delta))
        setMasterVolume(next)
    }

    func setDefaultOutputDevice(_ device: AudioOutputDevice) {
        let deviceID = device.id
        let status = CoreAudioHelpers.setPropertyData(
            objectID: CoreAudioHelpers.systemObject,
            selector: kAudioHardwarePropertyDefaultOutputDevice,
            value: deviceID
        )
        if status == noErr {
            // Rebuild active taps onto the new output device.
            let activeApps = trackedStreams.filter { $0.hasActiveTap }
            for app in activeApps {
                stopTap(for: app.id)
            }
            refreshOutputDevices()
            for app in activeApps {
                syncTapState(for: app)
            }
            updatePollingSchedule()
        } else {
            lastErrorMessage = "Failed to switch output device (OSStatus \(status))"
        }
    }

    // MARK: - Per-App Volume & Mute

    func setAppVolume(_ volume: Float, for appID: String) {
        let clamped = max(0, min(1, volume))
        guard let idx = trackedStreams.firstIndex(where: { $0.id == appID }) else { return }

        trackedStreams[idx].volume = clamped
        if clamped > 0.001 && trackedStreams[idx].isMuted {
            trackedStreams[idx].isMuted = false
        }

        if let bundleID = trackedStreams[idx].bundleID {
            savedVolumes[bundleID] = clamped
            savedMutes[bundleID] = trackedStreams[idx].isMuted
            persistAppStates()
        }

        if let uiIdx = appStreams.firstIndex(where: { $0.id == appID }) {
            appStreams[uiIdx].volume = trackedStreams[idx].volume
            appStreams[uiIdx].isMuted = trackedStreams[idx].isMuted
        }

        syncTapState(for: trackedStreams[idx])
    }

    func toggleAppMute(for appID: String) {
        guard let idx = trackedStreams.firstIndex(where: { $0.id == appID }) else { return }
        trackedStreams[idx].isMuted.toggle()

        if let bundleID = trackedStreams[idx].bundleID {
            savedMutes[bundleID] = trackedStreams[idx].isMuted
            persistAppStates()
        }

        if let uiIdx = appStreams.firstIndex(where: { $0.id == appID }) {
            appStreams[uiIdx].isMuted = trackedStreams[idx].isMuted
        }

        syncTapState(for: trackedStreams[idx])
    }

    func resetAppVolume(for appID: String) {
        guard let idx = trackedStreams.firstIndex(where: { $0.id == appID }) else { return }
        trackedStreams[idx].volume = 1.0
        trackedStreams[idx].isMuted = false
        if let bundleID = trackedStreams[idx].bundleID {
            savedVolumes.removeValue(forKey: bundleID)
            savedMutes.removeValue(forKey: bundleID)
            persistAppStates()
        }
        if let uiIdx = appStreams.firstIndex(where: { $0.id == appID }) {
            appStreams[uiIdx].volume = 1.0
            appStreams[uiIdx].isMuted = false
        }
        syncTapState(for: trackedStreams[idx])
    }

    func openSystemAudioCaptureSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Internal Discovery

    private func refreshOutputDevices() {
        let defaultID: AudioObjectID = CoreAudioHelpers.getPropertyData(
            objectID: CoreAudioHelpers.systemObject,
            selector: kAudioHardwarePropertyDefaultOutputDevice,
            defaultValue: kAudioObjectUnknown
        ) ?? kAudioObjectUnknown

        let deviceIDs: [AudioObjectID] = CoreAudioHelpers.getPropertyArray(
            objectID: CoreAudioHelpers.systemObject,
            selector: kAudioHardwarePropertyDevices
        )

        var devices: [AudioOutputDevice] = []
        for devID in deviceIDs {
            guard CoreAudioHelpers.outputStreamCount(for: devID) > 0 else { continue }
            let uid = CoreAudioHelpers.getStringProperty(
                objectID: devID,
                selector: kAudioDevicePropertyDeviceUID
            ) ?? "\(devID)"
            let name = CoreAudioHelpers.getStringProperty(
                objectID: devID,
                selector: kAudioDevicePropertyDeviceNameCFString
            ) ?? "Output Device"
            // Skip our own private aggregate tap devices if any are visible.
            if name.hasPrefix("LiquidMixer Tap") || name.hasPrefix("Shhifter Tap") { continue }

            let transport: UInt32 = CoreAudioHelpers.getPropertyData(
                objectID: devID,
                selector: kAudioDevicePropertyTransportType,
                defaultValue: 0
            ) ?? 0
            let volume = CoreAudioHelpers.getVirtualMainVolume(for: devID)
            let isMuted = CoreAudioHelpers.getMute(for: devID)
            let isDefault = (devID == defaultID)

            devices.append(
                AudioOutputDevice(
                    id: devID,
                    uid: uid,
                    name: name,
                    transportType: transport,
                    volume: volume,
                    isMuted: isMuted,
                    isDefault: isDefault
                )
            )
        }

        let sortedDevices = devices.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        if sortedDevices != outputDevices {
            outputDevices = sortedDevices
        }
        let output = sortedDevices.first(where: { $0.isDefault }) ?? sortedDevices.first
        let nextHeadphones = output.map(Self.isHeadphoneOutput) ?? false
        let headphonesChanged = (nextHeadphones != usesHeadphones)
        if headphonesChanged {
            usesHeadphones = nextHeadphones
        }
        if output != defaultOutputDevice || headphonesChanged {
            defaultOutputDevice = output
        }

        if let currentDefault = defaultOutputDevice, currentDefault.id != observedDeviceID {
            installDefaultDeviceListeners(for: currentDefault.id)
        }
    }

    private nonisolated static func isHeadphoneOutput(_ device: AudioOutputDevice) -> Bool {
        let streams: [AudioStreamID] = CoreAudioHelpers.getPropertyArray(
            objectID: device.id, selector: kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput
        )
        for stream in streams {
            let terminal = CoreAudioHelpers.getPropertyData(
                objectID: stream, selector: kAudioStreamPropertyTerminalType, defaultValue: UInt32(0)
            )
            if terminal == kAudioStreamTerminalTypeHeadphones { return true }
        }
        // Some USB and Bluetooth drivers omit the output terminal type.
        let names = ["headphone", "headset", "earphone", "airpods", "earbuds", "earpods",
                     "beats", "наушник", "гарнитур", "sluchátk"]
        return names.contains { device.name.localizedCaseInsensitiveContains($0) }
    }

    private func refreshAppStreams() {
        guard !isSystemSleeping else { return }

        let processIDs: [AudioObjectID] = CoreAudioHelpers.getPropertyArray(
            objectID: CoreAudioHelpers.systemObject,
            selector: kAudioHardwarePropertyProcessObjectList
        )

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let runningApplications = NSWorkspace.shared.runningApplications
        var eligibleProcessIDs = Set<AudioObjectID>()

        struct GroupedApp {
            var processObjectIDs: [AudioObjectID]
            var pid: pid_t
            var bundleID: String?
            var name: String
            var iconApp: NSRunningApplication?
            var isRunningOutput: Bool
        }

        var grouped: [String: GroupedApp] = [:]

        for procObjID in processIDs {
            let pid: pid_t = CoreAudioHelpers.getPropertyData(
                objectID: procObjID,
                selector: kAudioProcessPropertyPID,
                defaultValue: 0
            ) ?? 0
            guard pid > 0, pid != ownPID else { continue }

            let isRunningOutputVal: UInt32 = CoreAudioHelpers.getPropertyData(
                objectID: procObjID,
                selector: kAudioProcessPropertyIsRunningOutput,
                defaultValue: 0
            ) ?? 0
            let isRunningOutput = isRunningOutputVal != 0

            let rawBundleID = CoreAudioHelpers.getStringProperty(
                objectID: procObjID,
                selector: kAudioProcessPropertyBundleID
            )
            let runningApp = NSRunningApplication(processIdentifier: pid)
            let rawOrAppBundleID = rawBundleID ?? runningApp?.bundleIdentifier
            if rawOrAppBundleID == "com.apple.audio.DriverHelper" { continue }

            // Track kAudioProcessPropertyIsRunning / IsRunningOutput on every non-self audio process
            // (including idle helper/XPC processes) so playback start is caught immediately.
            eligibleProcessIDs.insert(procObjID)

            // Filter out background daemons unless they are actively playing audio & have a name.
            if runningApp == nil && !isRunningOutput { continue }

            let resolved = resolveDisplayApp(
                runningApp: runningApp,
                bundleID: rawOrAppBundleID,
                pid: pid,
                runningApplications: runningApplications
            )
            let canonicalBundleID = resolved.bundleID ?? rawOrAppBundleID
            let key = canonicalBundleID ?? "pid-\(pid)"

            if var entry = grouped[key] {
                if !entry.processObjectIDs.contains(procObjID) {
                    entry.processObjectIDs.append(procObjID)
                }
                entry.pid = min(entry.pid, resolved.pid)
                if entry.iconApp == nil {
                    entry.iconApp = resolved.iconApp
                }
                entry.isRunningOutput = entry.isRunningOutput || isRunningOutput
                grouped[key] = entry
            } else {
                grouped[key] = GroupedApp(
                    processObjectIDs: [procObjID],
                    pid: resolved.pid,
                    bundleID: canonicalBundleID,
                    name: resolved.name,
                    iconApp: resolved.iconApp,
                    isRunningOutput: isRunningOutput
                )
            }
        }

        syncProcessRunningOutputListeners(for: eligibleProcessIDs)

        var discovered: [AppAudioStream] = []

        for (key, entry) in grouped {
            let hasCustomSaved = entry.bundleID.flatMap { savedVolumes[$0] != nil || savedMutes[$0] == true } ?? false
            guard entry.isRunningOutput || hasCustomSaved || tapSessions[key] != nil else { continue }

            let sortedProcessIDs = entry.processObjectIDs.sorted()
            let existing = trackedStreams.first(where: { $0.id == key })
            let volume = existing?.volume ?? entry.bundleID.flatMap { savedVolumes[$0] } ?? 1.0
            let isMuted = existing?.isMuted ?? entry.bundleID.flatMap { savedMutes[$0] } ?? false
            let wantsCustomGain = Self.wantsCustomGain(volume: volume, isMuted: isMuted)

            // Resolve NSImage icon lazily and cache once per app key; never query IconServices
            // while the mixer panel is closed.
            let icon: NSImage?
            if let cached = iconCache[key] {
                icon = cached
            } else if isPanelVisible {
                if let fetched = entry.iconApp?.icon {
                    iconCache[key] = fetched
                    icon = fetched
                } else {
                    icon = fallbackAppIcon
                }
            } else {
                icon = existing?.icon
            }

            var stream = AppAudioStream(
                id: key,
                processObjectIDs: sortedProcessIDs,
                pid: entry.pid,
                bundleID: entry.bundleID,
                name: entry.name,
                icon: icon,
                volume: volume,
                isMuted: isMuted,
                isRunningOutput: entry.isRunningOutput,
                hasActiveTap: tapSessions[key] != nil
            )

            if entry.isRunningOutput {
                cancelIdleTapStop(for: key)
            }
            let activeTap = tapSessions[key]
            let needsRebuild = activeTap.map {
                $0.processObjectIDs != sortedProcessIDs || $0.outputDeviceUID != defaultOutputDevice?.uid
            } ?? false
            switch Self.tapLifecycleAction(
                isRunningOutput: entry.isRunningOutput,
                wantsCustomGain: wantsCustomGain,
                hasActiveTap: activeTap != nil,
                needsTapRebuild: needsRebuild
            ) {
            case .startOrRebuildTap:
                syncTapState(for: stream)
            case .stopImmediately:
                stopTap(for: key)
            case .scheduleIdleGraceStop:
                // Release CoreAudio tap after a short grace window so coreaudiod
                // drops PreventUserIdleSystemSleep and returns to ~0% CPU during silence.
                scheduleIdleTapStop(for: key)
            case .none:
                break
            }

            stream.hasActiveTap = tapSessions[key] != nil
            discovered.append(stream)
        }

        // Stop taps for apps that are no longer running.
        let activeKeys = Set(discovered.map(\.id))
        for key in Array(tapSessions.keys) where !activeKeys.contains(key) {
            stopTap(for: key)
        }
        for key in Array(idleTapTasks.keys) where !activeKeys.contains(key) {
            cancelIdleTapStop(for: key)
        }
        if iconCache.count > 64 {
            iconCache = iconCache.filter { activeKeys.contains($0.key) }
        }

        trackedStreams = discovered.sorted { lhs, rhs in
            if lhs.isRunningOutput != rhs.isRunningOutput { return lhs.isRunningOutput }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        publishStreamsIfNeeded()
        updatePollingSchedule()
    }

    private func publishStreamsIfNeeded() {
        // Avoid waking SwiftUI's offscreen NSHostingView while the panel is closed.
        guard isPanelVisible else { return }

        // Backfill any icons that were deferred while the panel was hidden.
        var needsIconBackfill = false
        for idx in trackedStreams.indices where trackedStreams[idx].icon == nil {
            let key = trackedStreams[idx].id
            if let cached = iconCache[key] {
                trackedStreams[idx].icon = cached
            } else if let app = NSRunningApplication(processIdentifier: trackedStreams[idx].pid),
                      let fetched = app.icon {
                iconCache[key] = fetched
                trackedStreams[idx].icon = fetched
            } else {
                trackedStreams[idx].icon = fallbackAppIcon
            }
            needsIconBackfill = true
        }

        let uiChanged = needsIconBackfill ||
            trackedStreams.count != appStreams.count ||
            zip(trackedStreams, appStreams).contains { !$0.hasSameUIState(as: $1) }
        if uiChanged {
            appStreams = trackedStreams
        }
    }

    private func resolveDisplayApp(
        runningApp: NSRunningApplication?,
        bundleID: String?,
        pid: pid_t,
        runningApplications: [NSRunningApplication]
    ) -> (bundleID: String?, name: String, pid: pid_t, iconApp: NSRunningApplication?) {
        // Electron/Chromium helper processes (e.g. "Discord Helper (Renderer)") often have no app icon.
        if let app = runningApp, app.activationPolicy == .regular {
            return (app.bundleIdentifier ?? bundleID, app.localizedName ?? "App", app.processIdentifier, app)
        }

        // Safari routes audio through WebKit helper processes (e.g. com.apple.WebKit.GPU / WebContent).
        if let bID = bundleID, bID.hasPrefix("com.apple.WebKit"),
           let safari = runningApplications.first(where: {
               $0.activationPolicy == .regular && $0.bundleIdentifier == "com.apple.Safari"
           }) {
            return (safari.bundleIdentifier, safari.localizedName ?? "Safari", safari.processIdentifier, safari)
        }

        if let bID = bundleID {
            let parts = bID.split(separator: ".")
            if parts.count >= 3 {
                let prefix = parts.prefix(3).joined(separator: ".")
                if let parent = runningApplications.first(where: {
                    $0.activationPolicy == .regular && ($0.bundleIdentifier?.hasPrefix(prefix) == true)
                }) {
                    return (parent.bundleIdentifier ?? prefix, parent.localizedName ?? appNameFallback(bundleID: bID, pid: pid), parent.processIdentifier, parent)
                }
            }
        }

        if let rawName = runningApp?.localizedName,
           let baseName = rawName.components(separatedBy: " Helper").first,
           baseName != rawName,
           let parent = runningApplications.first(where: {
               $0.activationPolicy == .regular && $0.localizedName == baseName
           }) {
            return (parent.bundleIdentifier ?? bundleID, parent.localizedName ?? baseName, parent.processIdentifier, parent)
        }

        let name = runningApp?.localizedName ?? appNameFallback(bundleID: bundleID, pid: pid)
        return (bundleID, name, pid, runningApp)
    }

    private func appNameFallback(bundleID: String?, pid: pid_t) -> String {
        bundleID?.components(separatedBy: ".").last ?? "Process \(pid)"
    }

    private func syncTapState(for app: AppAudioStream) {
        let wantsCustomGain = app.isMuted || app.volume < 0.999

        if !wantsCustomGain {
            stopTap(for: app.id)
            updatePollingSchedule()
            return
        }

        if isSystemSleeping {
            return
        }

        if let session = tapSessions[app.id] {
            if session.processObjectIDs == app.processObjectIDs,
               session.outputDeviceUID == defaultOutputDevice?.uid {
                session.updateGain(volume: app.volume, isMuted: app.isMuted)
                return
            }
            // Rebuild tap when helper PIDs or the default output device changed.
            stopTap(for: app.id)
        }

        // Do not start a new CoreAudio ProcessTap while the app is silent;
        // kAudioProcessPropertyIsRunningOutput will start it immediately on playback.
        guard app.isRunningOutput else {
            updatePollingSchedule()
            return
        }

        guard let outputUID = defaultOutputDevice?.uid else { return }
        cancelIdleTapStop(for: app.id)
        let session = ProcessTapSession(
            processObjectIDs: app.processObjectIDs,
            outputDeviceUID: outputUID,
            initialVolume: app.volume,
            isMuted: app.isMuted
        )

        do {
            try session.start()
            tapSessions[app.id] = session
            audioCapturePermissionDenied = false
            lastErrorMessage = nil
            if let idx = trackedStreams.firstIndex(where: { $0.id == app.id }) {
                trackedStreams[idx].hasActiveTap = true
            }
            updatePollingSchedule()
        } catch let error as CoreAudioError {
            if case let .osStatus(status, _) = error, status == -50 || status == kAudioHardwareIllegalOperationError {
                audioCapturePermissionDenied = true
            }
            lastErrorMessage = error.localizedDescription
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    private func scheduleIdleTapStop(for appID: String) {
        guard idleTapTasks[appID] == nil else { return }
        idleTapTasks[appID] = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(
                    for: .seconds(Self.idleTapGraceSeconds),
                    tolerance: .seconds(Self.idleTapGraceToleranceSeconds)
                )
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.idleTapTasks.removeValue(forKey: appID)
            guard !self.isSystemSleeping, let session = self.tapSessions[appID] else { return }

            var candidateIDs = Set(session.processObjectIDs)
            if let stream = self.trackedStreams.first(where: { $0.id == appID }) {
                candidateIDs.formUnion(stream.processObjectIDs)
            }
            let stillRunning = candidateIDs.contains { procObjID in
                let val: UInt32 = CoreAudioHelpers.getPropertyData(
                    objectID: procObjID,
                    selector: kAudioProcessPropertyIsRunningOutput,
                    defaultValue: 0
                ) ?? 0
                return val != 0
            }
            if stillRunning {
                self.refreshAppStreams()
                return
            }

            self.stopTap(for: appID)
            self.updatePollingSchedule()
        }
    }

    private func cancelIdleTapStop(for appID: String) {
        idleTapTasks.removeValue(forKey: appID)?.cancel()
    }

    func stopAllTaps() {
        for (_, task) in idleTapTasks {
            task.cancel()
        }
        idleTapTasks.removeAll()
        for (_, session) in tapSessions {
            session.stop()
        }
        tapSessions.removeAll()
        for idx in trackedStreams.indices {
            trackedStreams[idx].hasActiveTap = false
        }
        updatePollingSchedule()
    }

    private func stopTap(for appID: String) {
        cancelIdleTapStop(for: appID)
        if let session = tapSessions.removeValue(forKey: appID) {
            session.stop()
        }
        if let idx = trackedStreams.firstIndex(where: { $0.id == appID }) {
            trackedStreams[idx].hasActiveTap = false
        }
    }

    private func updateLocalDefaultDevice(volume: Float, isMuted: Bool) {
        if let idx = outputDevices.firstIndex(where: { $0.isDefault }) {
            outputDevices[idx].volume = volume
            outputDevices[idx].isMuted = isMuted
            defaultOutputDevice = outputDevices[idx]
        }
    }

    // MARK: - CoreAudio Listeners, Sleep/Wake & Adaptive Polling

    private func installSystemListeners() {
        let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyProcessObjectList
        ]

        for selector in selectors {
            var address = CoreAudioHelpers.makeAddress(selector: selector)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isSystemSleeping else { return }
                    if selector == kAudioHardwarePropertyProcessObjectList {
                        self.handleProcessRunningOutputChanged()
                    } else {
                        self.refreshAll()
                    }
                }
            }
            let status = AudioObjectAddPropertyListenerBlock(
                CoreAudioHelpers.systemObject,
                &address,
                DispatchQueue.main,
                block
            )
            if status == noErr {
                listenerBlocks.append((CoreAudioHelpers.systemObject, address, block))
            }
        }
    }

    private func syncProcessRunningOutputListeners(for eligibleProcessIDs: Set<AudioObjectID>) {
        // Remove stale listeners for exited CoreAudio process objects.
        for (objID, entries) in processListeners where !eligibleProcessIDs.contains(objID) {
            for (var address, block) in entries {
                AudioObjectRemovePropertyListenerBlock(objID, &address, DispatchQueue.main, block)
            }
            processListeners.removeValue(forKey: objID)
        }

        // CoreAudio HAL reliably delivers kAudioProcessPropertyIsRunning ('pir?') notifications
        // on playback start/stop, whereas kAudioProcessPropertyIsRunningOutput ('piro') may remain
        // silent on some macOS builds. Register both and inspect isRunningOutput in refreshAppStreams().
        let selectors: [AudioObjectPropertySelector] = [
            kAudioProcessPropertyIsRunning,
            kAudioProcessPropertyIsRunningOutput
        ]

        for objID in eligibleProcessIDs where processListeners[objID] == nil {
            var registered: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
            for selector in selectors {
                var address = CoreAudioHelpers.makeAddress(selector: selector)
                guard AudioObjectHasProperty(objID, &address) else { continue }
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    Task { @MainActor [weak self] in
                        self?.handleProcessRunningOutputChanged()
                    }
                }
                let status = AudioObjectAddPropertyListenerBlock(
                    objID,
                    &address,
                    DispatchQueue.main,
                    block
                )
                if status == noErr {
                    registered.append((address, block))
                }
            }
            if !registered.isEmpty {
                processListeners[objID] = registered
            }
        }
    }

    private func handleProcessRunningOutputChanged() {
        guard !isSystemSleeping else { return }
        if !isRefreshScheduled {
            // Leading-edge refresh: react immediately (0 ms delay) so muted/attenuated apps
            // are re-tapped as soon as playback resumes, then coalesce helper bursts for 50 ms.
            refreshAppStreams()
            isRefreshScheduled = true
            coalescedRefreshTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(Self.processRefreshCoalesceMs))
                guard let self, !Task.isCancelled else { return }
                let needsTrailing = self.hasPendingRefresh
                self.isRefreshScheduled = false
                self.hasPendingRefresh = false
                if needsTrailing && !self.isSystemSleeping {
                    self.refreshAppStreams()
                }
            }
        } else {
            hasPendingRefresh = true
        }
    }

    private func installWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let sleepObserver = center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleWillSleep()
            }
        }
        let wakeObserver = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleDidWake()
            }
        }
        workspaceObservers.append(contentsOf: [sleepObserver, wakeObserver])
    }

    private func handleWillSleep() {
        isSystemSleeping = true
        wakeRefreshTask?.cancel()
        wakeRefreshTask = nil
        coalescedRefreshTask?.cancel()
        coalescedRefreshTask = nil
        isRefreshScheduled = false
        hasPendingRefresh = false
        stopAllTaps()
        stopPolling()
    }

    private func handleDidWake() {
        isSystemSleeping = false
        refreshAll()
        updatePollingSchedule()
        wakeRefreshTask?.cancel()
        wakeRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Self.wakeFollowUpRefreshMs))
            guard let self, !Task.isCancelled, !self.isSystemSleeping else { return }
            self.refreshAll()
        }
    }

    private func installDefaultDeviceListeners(for deviceID: AudioObjectID) {
        for (objID, var addr, block) in deviceListeners {
            AudioObjectRemovePropertyListenerBlock(objID, &addr, DispatchQueue.main, block)
        }
        deviceListeners.removeAll()
        observedDeviceID = deviceID

        let selectors: [(AudioObjectPropertySelector, AudioObjectPropertyScope)] = [
            (kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput),
            (kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput),
            (kAudioDevicePropertyDataSource, kAudioDevicePropertyScopeOutput),
            (kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal)
        ]

        for (selector, scope) in selectors {
            var address = CoreAudioHelpers.makeAddress(selector: selector, scope: scope)
            guard AudioObjectHasProperty(deviceID, &address) else { continue }
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isSystemSleeping else { return }
                    if selector == kAudioDevicePropertyDeviceIsRunningSomewhere {
                        self.handleProcessRunningOutputChanged()
                        return
                    }
                    self.refreshOutputDevices()
                    if selector != kAudioDevicePropertyDataSource, Date() > self.suppressExternalVolumeHUDUntil,
                       let dev = self.defaultOutputDevice {
                        self.onExternalVolumeChange?(dev)
                    }
                }
            }
            let status = AudioObjectAddPropertyListenerBlock(
                deviceID,
                &address,
                DispatchQueue.main,
                block
            )
            if status == noErr {
                deviceListeners.append((deviceID, address, block))
            }
        }
    }

    private func updatePollingSchedule() {
        let schedule = Self.desiredPollSchedule(
            isSystemSleeping: isSystemSleeping,
            isPanelVisible: isPanelVisible,
            hasActiveTaps: !tapSessions.isEmpty
        )
        let desiredInterval = schedule?.interval

        guard desiredInterval != currentPollInterval else { return }
        stopPolling()
        currentPollInterval = desiredInterval

        guard let schedule else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: schedule.interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAppStreams()
            }
        }
        timer.tolerance = schedule.tolerance
        pollTimer = timer
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
        currentPollInterval = nil
    }

    // MARK: - Persistence

    private func loadPersistedAppStates() {
        if let vols = UserDefaults.standard.dictionary(forKey: volumeDefaultsKey) as? [String: Double] {
            savedVolumes = vols.mapValues { Float($0) }
        }
        if let mutes = UserDefaults.standard.dictionary(forKey: muteDefaultsKey) as? [String: Bool] {
            savedMutes = mutes
        }
    }

    private func persistAppStates() {
        UserDefaults.standard.set(savedVolumes.mapValues { Double($0) }, forKey: volumeDefaultsKey)
        UserDefaults.standard.set(savedMutes, forKey: muteDefaultsKey)
    }
}
