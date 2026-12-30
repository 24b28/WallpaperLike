import Foundation

/// Reasons why a display's wallpaper playback may be paused.
public struct PauseReasons: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let userPaused = PauseReasons(rawValue: 1 << 0)
    public static let occluded = PauseReasons(rawValue: 1 << 1)
    public static let fullscreenSpace = PauseReasons(rawValue: 1 << 2)
    public static let screenAsleep = PauseReasons(rawValue: 1 << 3)
    public static let onBattery = PauseReasons(rawValue: 1 << 4)
    public static let lowPowerMode = PauseReasons(rawValue: 1 << 5)
    public static let thermalCritical = PauseReasons(rawValue: 1 << 6)
    public static let secondaryDisplayPaused = PauseReasons(rawValue: 1 << 7)

    /// Reasons that warrant an immediate snapshot/freeze without waiting for the extended-pause debounce.
    public var requiresImmediateSnapshot: Bool {
        contains(.lowPowerMode) || contains(.thermalCritical)
    }
}

/// Thermal throttling tier mapped from `ProcessInfo.ThermalState`.
public enum ThermalThrottleLevel: Equatable, Sendable {
    case nominal
    case fair
    case seriousOrCritical

    public init(thermalState: ProcessInfo.ThermalState) {
        switch thermalState {
        case .nominal:
            self = .nominal
        case .fair:
            self = .fair
        case .serious, .critical:
            self = .seriousOrCritical
        @unknown default:
            self = .fair
        }
    }

    /// Multiplier applied to user playback rate when not frozen.
    public var rateMultiplier: Float {
        switch self {
        case .nominal: return 1.0
        case .fair: return 0.5
        case .seriousOrCritical: return 0.0
        }
    }
}

/// Explicit per-display playback lifecycle state.
public enum PlaybackLifecycleState: Equatable, Sendable {
    case playing
    case paused(PauseReasons)
    case snapshotted(PauseReasons)

    public var isPlaying: Bool {
        if case .playing = self { return true }
        return false
    }

    public var isSnapshotted: Bool {
        if case .snapshotted = self { return true }
        return false
    }

    public var pauseReasons: PauseReasons {
        switch self {
        case .playing:
            return []
        case .paused(let reasons), .snapshotted(let reasons):
            return reasons
        }
    }
}

/// Side-effect directives emitted by `PlaybackStateMachine` transitions.
public enum PlaybackTransitionAction: Equatable, Sendable {
    /// No engine change needed.
    case none
    /// Pause the live engine and schedule the extended-pause snapshot timer after `delay`.
    case pauseAndScheduleSnapshot(delay: TimeInterval)
    /// Immediately capture a snapshot frame and tear down the live engine to free decode buffers.
    case captureSnapshotAndTeardown
    /// Resume an already-warm paused engine and cancel any pending snapshot timer.
    case resumeWarmEngine
    /// Recreate the live engine from scratch, remove the static snapshot layer once ready, and play.
    case recreateEngineAndPlay
}

/// Pure, deterministic per-display playback state machine.
///
/// Lifecycle:
/// `playing` <-> `paused(reasons)` -> `snapshotted(reasons)` -> `playing`
public struct PlaybackStateMachine: Equatable, Sendable {
    public private(set) var state: PlaybackLifecycleState = .playing
    public var extendedPauseDelay: TimeInterval

    public init(
        initialState: PlaybackLifecycleState = .playing,
        extendedPauseDelay: TimeInterval = 45.0
    ) {
        self.state = initialState
        self.extendedPauseDelay = max(0, extendedPauseDelay)
    }

    /// Updates the active pause reasons and returns the action the runtime should execute.
    @discardableResult
    public mutating func updatePauseReasons(_ reasons: PauseReasons) -> PlaybackTransitionAction {
        if reasons.isEmpty {
            switch state {
            case .playing:
                return .none
            case .paused:
                state = .playing
                return .resumeWarmEngine
            case .snapshotted:
                state = .playing
                return .recreateEngineAndPlay
            }
        }

        // At least one pause reason is active.
        switch state {
        case .playing:
            if reasons.requiresImmediateSnapshot || extendedPauseDelay == 0 {
                state = .snapshotted(reasons)
                return .captureSnapshotAndTeardown
            } else {
                state = .paused(reasons)
                return .pauseAndScheduleSnapshot(delay: extendedPauseDelay)
            }

        case .paused:
            if reasons.requiresImmediateSnapshot {
                state = .snapshotted(reasons)
                return .captureSnapshotAndTeardown
            } else {
                state = .paused(reasons)
                return .none
            }

        case .snapshotted:
            state = .snapshotted(reasons)
            return .none
        }
    }

    /// Called when the extended-pause debounce timer fires.
    @discardableResult
    public mutating func didFireExtendedPauseTimer() -> PlaybackTransitionAction {
        switch state {
        case .paused(let reasons) where !reasons.isEmpty:
            state = .snapshotted(reasons)
            return .captureSnapshotAndTeardown
        case .playing, .paused, .snapshotted:
            return .none
        }
    }

    /// Computes effective playback rate given user preference, thermal state, and secondary-display policy.
    public static func effectivePlaybackRate(
        baseRate: Float,
        thermalLevel: ThermalThrottleLevel,
        isPrimaryOrActiveDisplay: Bool,
        secondaryPolicy: SecondaryDisplayPolicy
    ) -> Float {
        var rate = max(0.1, baseRate) * thermalLevel.rateMultiplier
        if !isPrimaryOrActiveDisplay {
            switch secondaryPolicy {
            case .fullSpeed:
                break
            case .halfRate:
                rate *= 0.5
            case .pause:
                return 0.0
            }
        }
        return rate
    }
}
