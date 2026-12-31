import Foundation
import XCTest
@testable import LiquidMixerCore

final class AudioEnginePolicyTests: XCTestCase {
    func testWantsCustomGainThresholdAndMute() {
        XCTAssertFalse(AudioMixerEngine.wantsCustomGain(volume: 1.0, isMuted: false))
        XCTAssertFalse(AudioMixerEngine.wantsCustomGain(volume: 0.9995, isMuted: false))
        XCTAssertTrue(AudioMixerEngine.wantsCustomGain(volume: 0.998, isMuted: false))
        XCTAssertTrue(AudioMixerEngine.wantsCustomGain(volume: 0.5, isMuted: false))
        XCTAssertTrue(AudioMixerEngine.wantsCustomGain(volume: 0.0, isMuted: false))
        XCTAssertTrue(AudioMixerEngine.wantsCustomGain(volume: 1.0, isMuted: true))
    }

    func testPollingScheduleThreeTiersAndSleep() {
        // System sleep must stop the timer completely regardless of panel/tap state.
        XCTAssertNil(
            AudioMixerEngine.desiredPollSchedule(isSystemSleeping: true, isPanelVisible: true, hasActiveTaps: true)
        )
        XCTAssertNil(
            AudioMixerEngine.desiredPollSchedule(isSystemSleeping: true, isPanelVisible: false, hasActiveTaps: false)
        )

        // Open popover uses fast 1.5s active polling.
        let open = AudioMixerEngine.desiredPollSchedule(isSystemSleeping: false, isPanelVisible: true, hasActiveTaps: false)
        XCTAssertEqual(open?.interval, AudioMixerEngine.activePollInterval)
        XCTAssertEqual(open?.tolerance, AudioMixerEngine.activePollTolerance)

        // Closed popover with active taps uses 3.0s background safety polling.
        let tappedBg = AudioMixerEngine.desiredPollSchedule(isSystemSleeping: false, isPanelVisible: false, hasActiveTaps: true)
        XCTAssertEqual(tappedBg?.interval, AudioMixerEngine.tappedBackgroundPollInterval)
        XCTAssertEqual(tappedBg?.tolerance, AudioMixerEngine.tappedBackgroundPollTolerance)

        // Closed popover without active taps drops to 8.0s low-power idle polling.
        let idle = AudioMixerEngine.desiredPollSchedule(isSystemSleeping: false, isPanelVisible: false, hasActiveTaps: false)
        XCTAssertEqual(idle?.interval, AudioMixerEngine.idlePollInterval)
        XCTAssertEqual(idle?.tolerance, AudioMixerEngine.idlePollTolerance)
    }

    func testTapLifecycleSchedulesIdleGraceStopOnSilence() {
        // Regression test for upstream v1.0.1 coreaudiod 12% CPU + PreventUserIdleSystemSleep leak.
        let action = AudioMixerEngine.tapLifecycleAction(
            isRunningOutput: false,
            wantsCustomGain: true,
            hasActiveTap: true,
            needsTapRebuild: false
        )
        XCTAssertEqual(action, .scheduleIdleGraceStop)
    }

    func testTapLifecycleNeverStartsTapWhileAppIsSilent() {
        let action = AudioMixerEngine.tapLifecycleAction(
            isRunningOutput: false,
            wantsCustomGain: true,
            hasActiveTap: false,
            needsTapRebuild: false
        )
        XCTAssertEqual(action, .none)
    }

    func testTapLifecycleStartsImmediatelyWhenPlaybackResumes() {
        let action = AudioMixerEngine.tapLifecycleAction(
            isRunningOutput: true,
            wantsCustomGain: true,
            hasActiveTap: false,
            needsTapRebuild: false
        )
        XCTAssertEqual(action, .startOrRebuildTap)
    }

    func testTapLifecycleRebuildsWhenHelperPIDsOrOutputDeviceChange() {
        let rebuild = AudioMixerEngine.tapLifecycleAction(
            isRunningOutput: true,
            wantsCustomGain: true,
            hasActiveTap: true,
            needsTapRebuild: true
        )
        XCTAssertEqual(rebuild, .startOrRebuildTap)

        let steady = AudioMixerEngine.tapLifecycleAction(
            isRunningOutput: true,
            wantsCustomGain: true,
            hasActiveTap: true,
            needsTapRebuild: false
        )
        XCTAssertEqual(steady, .none)
    }

    func testTapLifecycleStopsImmediatelyWhenResetToFullVolume() {
        XCTAssertEqual(
            AudioMixerEngine.tapLifecycleAction(
                isRunningOutput: true,
                wantsCustomGain: false,
                hasActiveTap: true,
                needsTapRebuild: false
            ),
            .stopImmediately
        )
        XCTAssertEqual(
            AudioMixerEngine.tapLifecycleAction(
                isRunningOutput: false,
                wantsCustomGain: false,
                hasActiveTap: true,
                needsTapRebuild: false
            ),
            .stopImmediately
        )
    }
}
