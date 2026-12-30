import XCTest
@testable import WallpaperLikeCore

final class PlaybackStateMachineTests: XCTestCase {
    func testPlayingToPausedAndWarmResume() {
        var machine = PlaybackStateMachine(extendedPauseDelay: 45.0)
        XCTAssertEqual(machine.state, .playing)

        let pauseAction = machine.updatePauseReasons([.occluded])
        XCTAssertEqual(pauseAction, .pauseAndScheduleSnapshot(delay: 45.0))
        XCTAssertEqual(machine.state, .paused([.occluded]))

        // Adding another normal pause reason keeps it paused with no duplicate action.
        let secondReasonAction = machine.updatePauseReasons([.occluded, .onBattery])
        XCTAssertEqual(secondReasonAction, .none)
        XCTAssertEqual(machine.state, .paused([.occluded, .onBattery]))

        // Removing only one reason keeps it paused.
        let partialClearAction = machine.updatePauseReasons([.onBattery])
        XCTAssertEqual(partialClearAction, .none)
        XCTAssertEqual(machine.state, .paused([.onBattery]))

        // Clearing all reasons before debounce timer fires resumes warm engine.
        let resumeAction = machine.updatePauseReasons([])
        XCTAssertEqual(resumeAction, .resumeWarmEngine)
        XCTAssertEqual(machine.state, .playing)
    }

    func testExtendedPauseTransitionsToSnapshottedAndRecreatesOnResume() {
        var machine = PlaybackStateMachine(extendedPauseDelay: 45.0)

        _ = machine.updatePauseReasons([.screenAsleep])
        XCTAssertEqual(machine.state, .paused([.screenAsleep]))

        let timerAction = machine.didFireExtendedPauseTimer()
        XCTAssertEqual(timerAction, .captureSnapshotAndTeardown)
        XCTAssertEqual(machine.state, .snapshotted([.screenAsleep]))

        // Firing timer again is a no-op.
        XCTAssertEqual(machine.didFireExtendedPauseTimer(), .none)

        // Resuming from snapshotted must recreate the engine.
        let resumeAction = machine.updatePauseReasons([])
        XCTAssertEqual(resumeAction, .recreateEngineAndPlay)
        XCTAssertEqual(machine.state, .playing)
    }

    func testLowPowerAndThermalCriticalSnapshotImmediately() {
        var machine = PlaybackStateMachine(extendedPauseDelay: 45.0)

        let lowPowerAction = machine.updatePauseReasons([.lowPowerMode])
        XCTAssertEqual(lowPowerAction, .captureSnapshotAndTeardown)
        XCTAssertEqual(machine.state, .snapshotted([.lowPowerMode]))

        // Resume, then test upgrading from paused -> immediate snapshot on thermalCritical.
        _ = machine.updatePauseReasons([])
        XCTAssertEqual(machine.state, .playing)

        _ = machine.updatePauseReasons([.occluded])
        XCTAssertEqual(machine.state, .paused([.occluded]))

        let thermalUpgrade = machine.updatePauseReasons([.occluded, .thermalCritical])
        XCTAssertEqual(thermalUpgrade, .captureSnapshotAndTeardown)
        XCTAssertEqual(machine.state, .snapshotted([.occluded, .thermalCritical]))
    }

    func testEffectivePlaybackRateThermalAndSecondaryDisplayScaling() {
        XCTAssertEqual(
            PlaybackStateMachine.effectivePlaybackRate(
                baseRate: 1.0,
                thermalLevel: .nominal,
                isPrimaryOrActiveDisplay: true,
                secondaryPolicy: .halfRate
            ),
            1.0,
            accuracy: 0.001
        )

        XCTAssertEqual(
            PlaybackStateMachine.effectivePlaybackRate(
                baseRate: 1.0,
                thermalLevel: .fair,
                isPrimaryOrActiveDisplay: true,
                secondaryPolicy: .fullSpeed
            ),
            0.5,
            accuracy: 0.001
        )

        XCTAssertEqual(
            PlaybackStateMachine.effectivePlaybackRate(
                baseRate: 1.0,
                thermalLevel: .fair,
                isPrimaryOrActiveDisplay: false,
                secondaryPolicy: .halfRate
            ),
            0.25,
            accuracy: 0.001
        )

        XCTAssertEqual(
            PlaybackStateMachine.effectivePlaybackRate(
                baseRate: 1.0,
                thermalLevel: .nominal,
                isPrimaryOrActiveDisplay: false,
                secondaryPolicy: .pause
            ),
            0.0,
            accuracy: 0.001
        )
    }
}
