import AppKit
import Foundation
import IOKit.ps

/// Snapshot of system power & display sleep state.
public struct PowerStateSnapshot: Equatable, Sendable {
    public let isScreenAsleep: Bool
    public let isOnBattery: Bool
    public let isLowPowerMode: Bool

    public init(isScreenAsleep: Bool = false, isOnBattery: Bool = false, isLowPowerMode: Bool = false) {
        self.isScreenAsleep = isScreenAsleep
        self.isOnBattery = isOnBattery
        self.isLowPowerMode = isLowPowerMode
    }
}

/// Observes display sleep/wake, IOKit AC/battery transitions, and macOS Low Power Mode.
@MainActor
public final class PowerMonitor {
    public private(set) var currentState: PowerStateSnapshot

    private var workspaceObservers: [NSObjectProtocol] = []
    private var lowPowerObserver: NSObjectProtocol?
    private var powerRunLoopSource: CFRunLoopSource?
    private let onChange: (PowerStateSnapshot) -> Void

    public init(onChange: @escaping (PowerStateSnapshot) -> Void) {
        self.onChange = onChange
        self.currentState = PowerStateSnapshot(
            isScreenAsleep: false,
            isOnBattery: Self.queryIsOnBattery(),
            isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
    }

    public func start() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        let sleepObs = wsCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.update(isScreenAsleep: true)
            }
        }

        let wakeObs = wsCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.update(isScreenAsleep: false)
            }
        }
        workspaceObservers = [sleepObs, wakeObs]

        lowPowerObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.update(isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
            }
        }

        installIOKitPowerSourceObserver()
        refreshNow()
    }

    public func stop() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            wsCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()

        if let lowPowerObserver {
            NotificationCenter.default.removeObserver(lowPowerObserver)
            self.lowPowerObserver = nil
        }

        if let source = powerRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
            powerRunLoopSource = nil
        }
    }

    public func refreshNow() {
        update(
            isOnBattery: Self.queryIsOnBattery(),
            isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
    }

    private func installIOKitPowerSourceObserver() {
        guard powerRunLoopSource == nil else { return }

        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOPowerSourceCallbackType = { context in
            guard let context else { return }
            let monitor = Unmanaged<PowerMonitor>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in
                monitor.update(isOnBattery: PowerMonitor.queryIsOnBattery())
            }
        }

        if let unmanagedSource = IOPSNotificationCreateRunLoopSource(callback, context) {
            let source = unmanagedSource.takeRetainedValue()
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            powerRunLoopSource = source
        }
    }

    private func update(
        isScreenAsleep: Bool? = nil,
        isOnBattery: Bool? = nil,
        isLowPowerMode: Bool? = nil
    ) {
        let next = PowerStateSnapshot(
            isScreenAsleep: isScreenAsleep ?? currentState.isScreenAsleep,
            isOnBattery: isOnBattery ?? currentState.isOnBattery,
            isLowPowerMode: isLowPowerMode ?? currentState.isLowPowerMode
        )
        guard next != currentState else { return }
        currentState = next
        onChange(next)
    }

    /// Queries IOKit power sources to determine whether the Mac is currently running on battery.
    public static func queryIsOnBattery() -> Bool {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return false
        }
        guard let type = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String? else {
            return false
        }
        return type == kIOPSBatteryPowerValue
    }
}
