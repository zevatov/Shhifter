import AppKit
import Carbon
import ServiceManagement
import SwiftUI

@MainActor
public enum LiquidMixerApp {
    public static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

/// Key status enables the active glass material in borderless panels.
final class KeyableGlassPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var mixerPanel: KeyableGlassPanel?
    private let mixerPresentation = MixerPresentation()
    private var revealTask: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?
    private var eventMonitor: Any?
    private var statusScrollMonitor: Any?
    private var mixerKeyRef: EventHotKeyRef?

    private let engine = AudioMixerEngine.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        setupMixerPanel()
        registerGlobalHotKey()
        setupDistributedCommands()

        DispatchQueue.main.async { [weak self] in
            self?.openMixerPanel()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openMixerPanel()
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if urls.contains(where: { $0.scheme == "shhifter" || $0.scheme == "liquidmixer" }) {
            openMixerPanel()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        engine.stopAllTaps()
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
        if let statusScrollMonitor {
            NSEvent.removeMonitor(statusScrollMonitor)
        }
        if let mixerKeyRef {
            UnregisterEventHotKey(mixerKeyRef)
        }
        DistributedNotificationCenter.default().removeObserver(self)
    }

    // MARK: - Status Bar

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.wantsLayer = true
            button.imagePosition = .imageOnly
            button.toolTip = "Shhifter"
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            button.action = #selector(statusItemPressed(_:))
            button.target = self
        }
        self.statusItem = item
        updateStatusIcon(engine.menuBarSymbol)
        engine.onMenuBarSymbolChange = { [weak self] symbol in
            self?.updateStatusIcon(symbol)
        }
        statusScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self,
                  let statusWindow = self.statusItem?.button?.window,
                  event.window == statusWindow,
                  let delta = ScrollVolumeHelper.volumeDelta(from: event, allowVertical: true) else {
                return event
            }
            self.engine.stepMasterVolume(delta: delta)
            return nil
        }
    }

    private func updateStatusIcon(_ symbol: String) {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        guard let button = statusItem?.button,
              let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Shhifter")?
                .withSymbolConfiguration(config) else { return }
        image.isTemplate = true

        if button.image != nil, let layer = button.layer {
            // A single key replaces any unfinished fade when volume changes rapidly.
            let fade = CATransition()
            fade.type = .fade
            fade.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.08 : 0.18
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(fade, forKey: "transition")
        }
        button.image = image
    }

    private func setupMixerPanel() {
        let panel = KeyableGlassPanel(
            contentRect: NSRect(x: 0, y: 0, width: MixerPopoverView.panelWidth, height: 420),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.animationBehavior = .none
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.level = .popUpMenu
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let rootView = MixerPopoverView(
            engine: engine,
            presentation: mixerPresentation,
            onContentSizeChanged: { [weak self] newSize in
                // Let SwiftUI finish the current layout before resizing its window.
                DispatchQueue.main.async { [weak self] in
                    self?.resizeMixerPanel(to: newSize)
                }
            }
        )

        let hosting = NSHostingView(rootView: rootView)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.sizingOptions = []
        hosting.frame = NSRect(x: 0, y: 0, width: MixerPopoverView.panelWidth, height: 240)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        self.mixerPanel = panel
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            NSLog("Shhifter launch-at-login toggle failed: %@", error.localizedDescription)
        }
    }

    @objc private func statusItemPressed(_ sender: NSStatusBarButton) {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseDown || event.modifierFlags.contains(.control) {
            closeMixerPanel()
            let menu = NSMenu()
            let login = menu.addItem(withTitle: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
            login.target = self
            login.state = SMAppService.mainApp.status == .enabled ? .on : .off
            menu.addItem(.separator())
            menu.addItem(withTitle: "Quit Shhifter", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
            NSMenu.popUpContextMenu(menu, with: event, for: sender)
            return
        }
        let point = NSEvent.mouseLocation
        let anchor = sender.window?.convertToScreen(sender.convert(sender.bounds, to: nil))
        let x = anchor.flatMap { $0.contains(point) ? $0.midX : nil } ?? point.x
        // Finish the menu bar event before changing the key window.
        DispatchQueue.main.async { [weak self] in
            guard let self, let panel = self.mixerPanel else { return }
            if panel.isVisible, panel.isKeyWindow, panel.frame.minX <= x, x <= panel.frame.maxX {
                self.closeMixerPanel()
            } else {
                self.openMixerPanel(click: NSPoint(x: x, y: point.y))
            }
        }
    }

    private func openMixerPanel(click: NSPoint? = nil) {
        guard let panel = mixerPanel else { return }

        engine.setPanelVisible(true)
        engine.refreshAll()

        let panelSize = panel.frame.size
        let pointer = click ?? NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) })
                ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        var x = visible.maxX - panelSize.width - 16
        if let click {
            x = click.x - panelSize.width / 2
        } else if let button = statusItem?.button, let window = button.window {
            let rect = window.convertToScreen(button.convert(button.bounds, to: nil))
            if screen.frame.intersects(rect), rect.midX > screen.frame.midX {
                x = rect.midX - panelSize.width / 2
            }
        }
        panel.setFrameOrigin(NSPoint(
            x: max(visible.minX + 8, min(x, visible.maxX - panelSize.width - 8)),
            y: visible.maxY - panelSize.height - 6
        ))
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        let opening = !panel.isVisible || !mixerPresentation.isPresented
        dismissTask?.cancel()
        dismissTask = nil
        panel.alphaValue = 1
        if opening {
            mixerPresentation.setPresented(false, reduceMotion: true)
        }
        panel.makeKeyAndOrderFront(nil)

        if opening {
            // Animate cards directly in SwiftUI (never panel.alphaValue) to avoid a rectangular backing halo.
            revealTask?.cancel()
            revealTask = Task { @MainActor [weak self, weak panel] in
                try? await Task.sleep(for: .milliseconds(20))
                guard !Task.isCancelled, let self, let panel, panel.isVisible else { return }
                let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                self.mixerPresentation.setPresented(true, reduceMotion: reduceMotion)
            }
        }

        let openedAt = ProcessInfo.processInfo.systemUptime
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard event.timestamp > openedAt else { return }
            // AppKit delivers global monitor callbacks on the main thread.
            MainActor.assumeIsolated { self?.closeMixerPanel() }
        }
    }

    private func resizeMixerPanel(to newSize: CGSize) {
        guard let panel = mixerPanel, newSize.height > 10 else { return }
        let targetSize = NSSize(width: max(MixerPopoverView.panelWidth, newSize.width), height: newSize.height)
        guard abs(panel.frame.height - targetSize.height) > 1 || abs(panel.frame.width - targetSize.width) > 1 else {
            return
        }
        // Keep the top edge anchored while expanding/collapsing downward.
        let topY = panel.frame.maxY
        let newOrigin = NSPoint(x: panel.frame.origin.x, y: topY - targetSize.height)
        panel.setFrame(NSRect(origin: newOrigin, size: targetSize), display: true, animate: false)
    }

    private func closeMixerPanel() {
        engine.setPanelVisible(false)
        revealTask?.cancel()
        revealTask = nil
        dismissTask?.cancel()
        dismissTask = nil
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        guard let panel = mixerPanel, panel.isVisible else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        mixerPresentation.setPresented(false, reduceMotion: reduceMotion)
        let delayMs = reduceMotion ? 90 : 150
        dismissTask = Task { @MainActor [weak self, weak panel] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self, let panel else { return }
            panel.orderOut(nil)
            self.mixerPresentation.reset()
        }
    }

    // MARK: - Global shortcuts

    private func registerGlobalHotKey() {
        let signature = OSType(0x4C4D5852) // 'LMXR'

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                var key = EventHotKeyID()
                guard let userData, let event,
                      GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                        EventParamType(typeEventHotKeyID), nil,
                                        MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
                      key.signature == 0x4C4D5852 else { return OSStatus(eventNotHandledErr) }
                let delegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    delegate.openMixerPanel()
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            nil
        )

        let result = RegisterEventHotKey(
            UInt32(kVK_ANSI_M), UInt32(controlKey | optionKey | cmdKey),
            EventHotKeyID(signature: signature, id: 2),
            GetApplicationEventTarget(), 0, &mixerKeyRef
        )
        if result == noErr {
            statusItem?.button?.toolTip = "Shhifter (⌃⌥⌘M)"
        } else {
            NSLog("Shhifter shortcut unavailable (%d)", result)
        }
    }

    // MARK: - Control Center Commands

    private func setupDistributedCommands() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(
            forName: Notification.Name("com.liquidmixer.openMixer"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.openMixerPanel()
            }
        }

        center.addObserver(
            forName: Notification.Name("com.liquidmixer.toggleMute"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.engine.toggleMasterMute()
            }
        }
    }
}
