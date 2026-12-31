import AppKit
import SwiftUI

@MainActor
@Observable
final class MixerPresentation {
    private(set) var isPresented = false
    private(set) var showsOutputs = false
    private(set) var reservesOutputSpace = false

    @ObservationIgnored private var pendingExpansion: Task<Void, Never>?

    func setPresented(_ presented: Bool, reduceMotion: Bool) {
        let motion: Animation? = reduceMotion
            ? .easeOut(duration: 0.08)
            : (presented ? .easeOut(duration: 0.18) : .easeIn(duration: 0.12))
        withAnimation(motion) {
            isPresented = presented
        }
    }

    func setExpanded(_ expanded: Bool, reduceMotion: Bool) {
        pendingExpansion?.cancel()
        if expanded && !reservesOutputSpace {
            // AppKit must commit the new hosting bounds outside the SwiftUI animation.
            reservesOutputSpace = true
            pendingExpansion = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(40))
                guard !Task.isCancelled else { return }
                self?.animate(true, reduceMotion: reduceMotion)
            }
        } else {
            animate(expanded, reduceMotion: reduceMotion)
        }
    }

    private func animate(_ expanded: Bool, reduceMotion: Bool) {
        let motion: Animation? = reduceMotion ? nil : .smooth(duration: 0.32)
        withAnimation(motion, completionCriteria: .removed) {
            showsOutputs = expanded
        } completion: { [weak self] in
            guard let self, !self.showsOutputs else { return }
            self.reservesOutputSpace = false
        }
    }

    func reset() {
        pendingExpansion?.cancel()
        isPresented = false
        showsOutputs = false
        reservesOutputSpace = false
    }
}

struct MixerPopoverView: View {
    nonisolated static let panelWidth: CGFloat = 312

    @Bindable var engine: AudioMixerEngine
    let presentation: MixerPresentation

    let onContentSizeChanged: (CGSize) -> Void

    var body: some View {
        let hasSound = engine.defaultOutputDevice != nil
        let extra = SoundOutputCard.drawerHeight(for: engine.outputDevices.count)
        // The window grows once before unfolding, then shrinks only after folding.
        let reserved = presentation.reservesOutputSpace ? extra : 0

        VStack(spacing: 12) {
            if let device = engine.defaultOutputDevice {
                SoundOutputCard(engine: engine, device: device, presentation: presentation)
            }

            VStack(spacing: 12) {
                if engine.audioCapturePermissionDenied { permissionBanner }
                appsSection
            }
            .onGeometryChange(for: CGSize.self) { proxy in
                let header = hasSound ? SoundOutputCard.compactHeight + 12 + reserved : 0
                return CGSize(width: Self.panelWidth, height: proxy.size.height + header + 20)
            } action: { newSize in
                onContentSizeChanged(newSize)
            }
        }
        .padding(10)
        .frame(width: Self.panelWidth)
        .fixedSize(horizontal: false, vertical: true)
        .opacity(presentation.isPresented ? 1 : 0)
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Per-App Streams

    @ViewBuilder
    private var appsSection: some View {
        if engine.appStreams.isEmpty {
            NativeLiquidGlass {
                HStack(spacing: 10) {
                    Image(systemName: "waveform")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.65))
                    Text("No active audio apps")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.75))
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
        } else {
            ScrollView {
                VStack(spacing: 12) {
                    ForEach(engine.appStreams) { app in
                        appCard(for: app)
                    }
                }
            }
            .frame(height: min(340, CGFloat(engine.appStreams.count) * 76 - 12))
            .scrollIndicators(.hidden)
        }
    }

    @ViewBuilder
    private func appCard(for app: AppAudioStream) -> some View {
        let volumeBinding = Binding<Float>(
            get: {
                engine.appStreams.first(where: { $0.id == app.id })?.volume ?? app.volume
            },
            set: {
                engine.setAppVolume($0, for: app.id)
            }
        )

        LiquidGlassCard(
            title: app.name,
            subtitle: app.isMuted ? "Muted" : "\(Int(round(app.volume * 100)))%",
            volume: volumeBinding,
            isMuted: app.isMuted,
            allowVerticalScroll: engine.appStreams.count <= 4,
            leadingIcon: {
                Button {
                    engine.toggleAppMute(for: app.id)
                } label: {
                    if let nsIcon = app.icon {
                        Image(nsImage: nsIcon)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 22, height: 22)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .opacity(app.isMuted ? 0.45 : 1.0)
                    } else {
                        Image(systemName: "app.fill")
                            .font(.system(size: 15))
                    }
                }
                .buttonStyle(.plain)
                .help("Click to Mute / Unmute \(app.name)")
            },
            trailingButton: {
                Button {
                    engine.toggleAppMute(for: app.id)
                } label: {
                    Image(systemName: app.speakerIconName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(app.isMuted ? Color.white.opacity(0.45) : Color.white.opacity(0.9))
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.white.opacity(app.isMuted ? 0.08 : 0.16)))
                        .contentTransition(.opacity)
                        .animation(.easeInOut(duration: 0.18), value: app.speakerIconName)
                }
                .buttonStyle(.plain)
                .help(app.isMuted ? "Unmute \(app.name)" : "Mute \(app.name)")
            }
        )
        .contextMenu {
            Button("Reset Volume to 100%") {
                engine.resetAppVolume(for: app.id)
            }
            Button(app.isMuted ? "Unmute" : "Mute") {
                engine.toggleAppMute(for: app.id)
            }
        }
    }

    // MARK: - Permission Banner

    private var permissionBanner: some View {
        NativeLiquidGlass(cornerRadius: 22) {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.yellow)

                VStack(alignment: .leading, spacing: 2) {
                    Text("System Audio Permission Needed")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white)
                    Text("Allow system audio only. Screen recording is not needed.")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.7))
                }

                Spacer()

                Button {
                    engine.openSystemAudioCaptureSettings()
                } label: {
                    Text("Open")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.white.opacity(0.18)))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
        }
    }
}
