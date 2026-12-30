import Foundation

/// Observes `ProcessInfo.thermalStateDidChangeNotification` and maps thermal pressure to throttling levels.
@MainActor
public final class ThermalMonitor {
    public private(set) var currentLevel: ThermalThrottleLevel

    private var observer: NSObjectProtocol?
    private let onChange: (ThermalThrottleLevel) -> Void

    public init(onChange: @escaping (ThermalThrottleLevel) -> Void) {
        self.onChange = onChange
        self.currentLevel = ThermalThrottleLevel(thermalState: ProcessInfo.processInfo.thermalState)
    }

    public func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let next = ThermalThrottleLevel(thermalState: ProcessInfo.processInfo.thermalState)
                guard next != self.currentLevel else { return }
                self.currentLevel = next
                self.onChange(next)
            }
        }
    }

    public func stop() {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
    }
}
