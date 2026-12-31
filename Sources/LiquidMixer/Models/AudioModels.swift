import AppKit
import CoreAudio
import Foundation

/// Represents a physical or virtual macOS audio output device.
struct AudioOutputDevice: Identifiable, Equatable, Sendable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let transportType: UInt32
    var volume: Float
    var isMuted: Bool
    var isDefault: Bool

    func menuBarSymbol(usesHeadphones: Bool) -> String {
        guard !isMuted, volume > 0.001 else { return "speaker.slash.fill" }
        return usesHeadphones ? "headphones" : volumeIcon(for: volume)
    }

    var iconName: String {
        if isMuted || volume <= 0.001 {
            return "speaker.slash.fill"
        }
        switch transportType {
        case kAudioDeviceTransportTypeBluetooth,
             kAudioDeviceTransportTypeBluetoothLE:
            return "headphones"
        case kAudioDeviceTransportTypeAirPlay:
            return "airplayaudio"
        case kAudioDeviceTransportTypeHDMI,
             kAudioDeviceTransportTypeDisplayPort:
            return "display"
        case kAudioDeviceTransportTypeUSB:
            return "hifispeaker.fill"
        default:
            if name.localizedCaseInsensitiveContains("Headphone") ||
               name.localizedCaseInsensitiveContains("AirPods") ||
               name.localizedCaseInsensitiveContains("Beats") {
                return "headphones"
            }
            return volumeIcon(for: volume)
        }
    }

    private func volumeIcon(for level: Float) -> String {
        switch level {
        case ..<0.33: "speaker.wave.1.fill"
        case ..<0.66: "speaker.wave.2.fill"
        default: "speaker.wave.3.fill"
        }
    }
}

/// Represents an application producing audio on macOS (aggregating all its helper processes).
struct AppAudioStream: Identifiable, @unchecked Sendable {
    let id: String
    let processObjectIDs: [AudioObjectID]
    let pid: pid_t
    let bundleID: String?
    let name: String
    var icon: NSImage?
    var volume: Float
    var isMuted: Bool
    var isRunningOutput: Bool
    var hasActiveTap: Bool

    var effectiveVolume: Float {
        isMuted ? 0 : volume
    }

    func hasSameUIState(as other: AppAudioStream) -> Bool {
        id == other.id &&
        name == other.name &&
        volume == other.volume &&
        isMuted == other.isMuted &&
        (icon != nil) == (other.icon != nil)
    }

    var speakerIconName: String {
        if isMuted || volume <= 0.001 {
            return "speaker.slash.fill"
        } else if volume < 0.33 {
            return "speaker.wave.1.fill"
        } else if volume < 0.66 {
            return "speaker.wave.2.fill"
        } else {
            return "speaker.wave.3.fill"
        }
    }
}
