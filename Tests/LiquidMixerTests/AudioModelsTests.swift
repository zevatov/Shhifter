import AppKit
import CoreAudio
import Foundation
import XCTest
@testable import LiquidMixerCore

final class AudioModelsTests: XCTestCase {
    func testAppAudioStreamHasSameUIStateIgnoresInternalCoreAudioChurn() {
        let icon = NSImage(systemSymbolName: "app.fill", accessibilityDescription: nil)
        let first = AppAudioStream(
            id: "org.mozilla.firefox",
            processObjectIDs: [101, 102],
            pid: 14217,
            bundleID: "org.mozilla.firefox",
            name: "Firefox",
            icon: icon,
            volume: 0.75,
            isMuted: false,
            isRunningOutput: true,
            hasActiveTap: true
        )
        let second = AppAudioStream(
            id: "org.mozilla.firefox",
            processObjectIDs: [101, 102, 199],
            pid: 14235,
            bundleID: "org.mozilla.firefox",
            name: "Firefox",
            icon: icon,
            volume: 0.75,
            isMuted: false,
            isRunningOutput: false,
            hasActiveTap: false
        )

        XCTAssertTrue(first.hasSameUIState(as: second))
    }

    func testAppAudioStreamHasSameUIStateDetectsVisibleChanges() {
        let icon = NSImage(systemSymbolName: "app.fill", accessibilityDescription: nil)
        let base = AppAudioStream(
            id: "com.apple.Safari",
            processObjectIDs: [10],
            pid: 100,
            bundleID: "com.apple.Safari",
            name: "Safari",
            icon: icon,
            volume: 0.8,
            isMuted: false,
            isRunningOutput: true,
            hasActiveTap: true
        )

        var volumeChanged = base
        volumeChanged.volume = 0.6
        XCTAssertFalse(base.hasSameUIState(as: volumeChanged))

        var muteChanged = base
        muteChanged.isMuted = true
        XCTAssertFalse(base.hasSameUIState(as: muteChanged))

        var iconMissing = base
        iconMissing.icon = nil
        XCTAssertFalse(base.hasSameUIState(as: iconMissing))
    }

    func testAppAudioStreamEffectiveVolumeAndSpeakerIcons() {
        var stream = AppAudioStream(
            id: "test",
            processObjectIDs: [1],
            pid: 1,
            bundleID: "com.test.app",
            name: "Test",
            icon: nil,
            volume: 0.9,
            isMuted: false,
            isRunningOutput: true,
            hasActiveTap: false
        )
        XCTAssertEqual(stream.effectiveVolume, 0.9, accuracy: 1e-6)
        XCTAssertEqual(stream.speakerIconName, "speaker.wave.3.fill")

        stream.volume = 0.5
        XCTAssertEqual(stream.speakerIconName, "speaker.wave.2.fill")

        stream.volume = 0.2
        XCTAssertEqual(stream.speakerIconName, "speaker.wave.1.fill")

        stream.volume = 0.0
        XCTAssertEqual(stream.speakerIconName, "speaker.slash.fill")

        stream.volume = 0.8
        stream.isMuted = true
        XCTAssertEqual(stream.effectiveVolume, 0.0, accuracy: 1e-6)
        XCTAssertEqual(stream.speakerIconName, "speaker.slash.fill")
    }

    func testAudioOutputDeviceMenuBarAndTransportIcons() {
        let speakers = AudioOutputDevice(
            id: 1,
            uid: "BuiltInSpeakerDevice",
            name: "MacBook Pro Speakers",
            transportType: kAudioDeviceTransportTypeBuiltIn,
            volume: 0.7,
            isMuted: false,
            isDefault: true
        )
        XCTAssertEqual(speakers.menuBarSymbol(usesHeadphones: false), "speaker.wave.3.fill")
        XCTAssertEqual(speakers.menuBarSymbol(usesHeadphones: true), "headphones")
        XCTAssertEqual(speakers.iconName, "speaker.wave.3.fill")

        let mutedHeadphones = AudioOutputDevice(
            id: 2,
            uid: "AirPods",
            name: "AirPods Pro",
            transportType: kAudioDeviceTransportTypeBluetooth,
            volume: 0.5,
            isMuted: true,
            isDefault: false
        )
        XCTAssertEqual(mutedHeadphones.menuBarSymbol(usesHeadphones: true), "speaker.slash.fill")
        XCTAssertEqual(mutedHeadphones.iconName, "speaker.slash.fill")

        let bluetooth = AudioOutputDevice(
            id: 3,
            uid: "BT",
            name: "Sony WH-1000XM5",
            transportType: kAudioDeviceTransportTypeBluetooth,
            volume: 0.6,
            isMuted: false,
            isDefault: false
        )
        XCTAssertEqual(bluetooth.iconName, "headphones")
    }

    @MainActor
    func testSoundOutputCardDrawerHeightCapsAtSixDevices() {
        XCTAssertEqual(SoundOutputCard.drawerHeight(for: 1), 98)
        XCTAssertEqual(SoundOutputCard.drawerHeight(for: 3), 162)
        XCTAssertEqual(SoundOutputCard.drawerHeight(for: 6), 258)
        XCTAssertEqual(SoundOutputCard.drawerHeight(for: 10), 258)
    }
}
