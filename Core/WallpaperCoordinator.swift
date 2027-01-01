import AppKit
import Combine
import CoreGraphics
import Foundation
import QuartzCore
import WallpaperLikeEngines

/// Coordinates displays, wallpaper engines, smart-pause monitors, lifecycle state machines, and config persistence.
@MainActor
public final class WallpaperCoordinator: ObservableObject {
    @Published public private(set) var config: AppConfig
    @Published public private(set) var displays: [ConnectedDisplayInfo] = []
    @Published public private(set) var displayStates: [CGDirectDisplayID: PlaybackLifecycleState] = [:]
    @Published public private(set) var powerState: PowerStateSnapshot = PowerStateSnapshot()
    @Published public private(set) var thermalLevel: ThermalThrottleLevel = .nominal
    @Published public private(set) var lastError: String?
    @Published public private(set) var sceneUnsupportedFeatures: [CGDirectDisplayID: [String]] = [:]
    @Published public private(set) var isTranscoding: Bool = false
    @Published public private(set) var transcodeStatus: String?

    private final class DisplaySession {
        let displayID: CGDirectDisplayID
        var engine: (any WallpaperEngine)?
        var stateMachine: PlaybackStateMachine
        var extendedPauseTask: Task<Void, Never>?
        var startTask: Task<Void, Never>?
        var activeMediaPath: String?

        init(displayID: CGDirectDisplayID, extendedPauseDelay: TimeInterval) {
            self.displayID = displayID
            self.stateMachine = PlaybackStateMachine(
                initialState: .playing,
                extendedPauseDelay: extendedPauseDelay
            )
        }
    }

    private let configStore: ConfigStore
    private let windowManager: DisplayWindowManager
    private var occlusionMonitor: OcclusionMonitor?
    private var powerMonitor: PowerMonitor?
    private var thermalMonitor: ThermalMonitor?

    private var sessions: [CGDirectDisplayID: DisplaySession] = [:]
    private var latestOcclusion: OcclusionUpdate = OcclusionUpdate(perDisplay: [:], activeDisplayID: nil)
    private var isStarted = false

    public init(configStore: ConfigStore = ConfigStore()) {
        self.configStore = configStore
        let loaded = configStore.loadSync()
        self.config = loaded
        self.windowManager = DisplayWindowManager(usePlusOneLevelOffset: loaded.useDesktopWindowLevelPlusOne)
    }

    public func start() {
        guard !isStarted else { return }
        isStarted = true

        windowManager.onDisplaysChanged = { [weak self] connected, added, removed in
            self?.handleDisplaysChanged(connected: connected, added: added, removed: removed)
        }
        windowManager.start()

        let power = PowerMonitor { [weak self] snapshot in
            self?.powerState = snapshot
            self?.reevaluateAllDisplays()
        }
        power.start()
        self.powerState = power.currentState
        self.powerMonitor = power

        let thermal = ThermalMonitor { [weak self] level in
            self?.thermalLevel = level
            self?.reevaluateAllDisplays()
        }
        thermal.start()
        self.thermalLevel = thermal.currentLevel
        self.thermalMonitor = thermal

        let occlusion = OcclusionMonitor { [weak self] update in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.latestOcclusion = update
                self.reevaluateAllDisplays()
            }
        }
        occlusion.start()
        self.occlusionMonitor = occlusion

        reevaluateAllDisplays()
    }

    public func stop() {
        guard isStarted else { return }
        isStarted = false

        occlusionMonitor?.stop()
        occlusionMonitor = nil
        powerMonitor?.stop()
        powerMonitor = nil
        thermalMonitor?.stop()
        thermalMonitor = nil

        for session in sessions.values {
            session.extendedPauseTask?.cancel()
            session.startTask?.cancel()
            session.engine?.teardown()
            session.engine = nil
        }
        sessions.removeAll()
        displayStates.removeAll()

        windowManager.stop()
        try? configStore.saveSync(config)
    }

    // MARK: - User Actions & Config Mutations

    public func toggleGlobalPause() {
        updateGlobalConfig { $0.isGloballyPaused.toggle() }
    }

    public func setWallpaperURL(_ url: URL?, for displayID: CGDirectDisplayID) {
        updateDisplayConfig(for: displayID) { displayConfig in
            displayConfig.mediaPath = url?.path
        }
    }

    public func setWebURLString(_ urlString: String?, for displayID: CGDirectDisplayID) {
        updateDisplayConfig(for: displayID) { displayConfig in
            displayConfig.webURLString = urlString
        }
    }

    /// Runs a one-time hardware VideoToolbox HEVC ingest transcode matched to `displayID` and switches to the output.
    public func transcodeCurrentVideoToHEVC(
        for displayID: CGDirectDisplayID,
        targetFPS: Int = 30,
        stripAudio: Bool = true
    ) {
        guard !isTranscoding,
              let sourceURL = config.displayConfig(for: displayID).mediaURL else {
            return
        }
        let display = displays.first(where: { $0.id == displayID })
        let scale = display?.backingScaleFactor ?? 1.0
        let maxW = Int((display?.frame.width ?? 1920) * min(scale, 1.5))
        let maxH = Int((display?.frame.height ?? 1080) * min(scale, 1.5))

        isTranscoding = true
        transcodeStatus = "Transcoding \(sourceURL.lastPathComponent) to HEVC \(targetFPS)fps…"
        lastError = nil

        let options = HEVCTranscodeOptions(
            maxWidth: maxW,
            maxHeight: maxH,
            targetFPS: targetFPS,
            stripAudio: stripAudio
        )

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let outputURL = try await HEVCIngestTranscoder.transcode(sourceURL: sourceURL, options: options)
                self.isTranscoding = false
                self.transcodeStatus = "Optimized: \(outputURL.lastPathComponent)"
                self.setWallpaperURL(outputURL, for: displayID)
            } catch {
                self.isTranscoding = false
                self.transcodeStatus = nil
                self.lastError = error.localizedDescription
            }
        }
    }

    public func updateDisplayConfig(
        for displayID: CGDirectDisplayID,
        _ mutate: (inout DisplayWallpaperConfig) -> Void
    ) {
        var displayConfig = config.displayConfig(for: displayID)
        let previous = displayConfig
        mutate(&displayConfig)
        guard displayConfig != previous else { return }

        config.setDisplayConfig(displayConfig, for: displayID)
        configStore.save(config)
        applyDisplayConfigChange(displayConfig, previous: previous, for: displayID)
    }

    public func updateGlobalConfig(_ mutate: (inout AppConfig) -> Void) {
        let previous = config
        mutate(&config)
        guard config != previous else { return }

        configStore.save(config)

        if config.useDesktopWindowLevelPlusOne != previous.useDesktopWindowLevelPlusOne {
            windowManager.usePlusOneLevelOffset = config.useDesktopWindowLevelPlusOne
        }

        if config.extendedPauseSnapshotDelaySeconds != previous.extendedPauseSnapshotDelaySeconds {
            for session in sessions.values {
                session.stateMachine.extendedPauseDelay = config.extendedPauseSnapshotDelaySeconds
            }
        }

        reevaluateAllDisplays()
    }

    // MARK: - Display Lifecycle

    private func handleDisplaysChanged(
        connected: [ConnectedDisplayInfo],
        added: Set<CGDirectDisplayID>,
        removed: Set<CGDirectDisplayID>
    ) {
        self.displays = connected

        for displayID in removed {
            if let session = sessions.removeValue(forKey: displayID) {
                session.extendedPauseTask?.cancel()
                session.startTask?.cancel()
                session.engine?.teardown()
                session.engine = nil
            }
            displayStates.removeValue(forKey: displayID)
        }

        for display in connected {
            let displayID = display.id
            let displayConfig = config.displayConfig(for: displayID)
            if let window = windowManager.window(for: displayID) {
                window.setDimmingOpacity(displayConfig.dimmingOpacity)
            }

            if let existing = sessions[displayID] {
                if let window = windowManager.window(for: displayID) {
                    existing.engine?.updateBounds(window.engineHostLayer.bounds)
                    existing.engine?.setRetinaScale(
                        useNativeRetinaScale: displayConfig.useNativeRetinaScale,
                        backingScaleFactor: display.backingScaleFactor
                    )
                }
            } else {
                let session = DisplaySession(
                    displayID: displayID,
                    extendedPauseDelay: config.extendedPauseSnapshotDelaySeconds
                )
                sessions[displayID] = session
                displayStates[displayID] = session.stateMachine.state
                if displayConfig.hasActiveSource {
                    startOrReloadEngine(for: displayID)
                }
            }
        }

        if !added.isEmpty || !removed.isEmpty {
            occlusionMonitor?.triggerCheck()
        }
        reevaluateAllDisplays()
    }

    private func applyDisplayConfigChange(
        _ current: DisplayWallpaperConfig,
        previous: DisplayWallpaperConfig,
        for displayID: CGDirectDisplayID
    ) {
        let window = windowManager.window(for: displayID)
        let backingScale = displays.first(where: { $0.id == displayID })?.backingScaleFactor ?? 2.0

        if current.dimmingOpacity != previous.dimmingOpacity {
            window?.setDimmingOpacity(current.dimmingOpacity)
        }

        let needsEngineReload = current.kind != previous.kind
            || current.mediaPath != previous.mediaPath
            || current.webURLString != previous.webURLString
            || current.targetFPS != previous.targetFPS
            || current.metalRenderScale != previous.metalRenderScale
            || current.enableMouseTracking != previous.enableMouseTracking
            || current.metalVideoPostProcessPath != previous.metalVideoPostProcessPath

        if needsEngineReload {
            if !current.hasActiveSource {
                tearDownEngineAndClearSnapshot(for: displayID)
            } else {
                startOrReloadEngine(for: displayID)
            }
            return
        }

        guard let session = sessions[displayID], let engine = session.engine else {
            return
        }

        if current.fillMode != previous.fillMode {
            engine.setFillMode(current.fillMode)
        }
        if current.isMuted != previous.isMuted || current.volume != previous.volume {
            engine.setAudio(muted: current.isMuted, volume: current.volume)
        }
        if current.useNativeRetinaScale != previous.useNativeRetinaScale {
            engine.setRetinaScale(
                useNativeRetinaScale: current.useNativeRetinaScale,
                backingScaleFactor: backingScale
            )
        }
        if current.playbackRate != previous.playbackRate {
            applyEffectiveRate(for: displayID)
        }
    }

    // MARK: - Smart Pause Evaluation

    private func reevaluateAllDisplays() {
        for display in displays {
            reevaluateDisplay(display.id)
        }
    }

    private func reevaluateDisplay(_ displayID: CGDirectDisplayID) {
        guard let session = sessions[displayID] else { return }
        let reasons = computePauseReasons(for: displayID)
        let action = session.stateMachine.updatePauseReasons(reasons)
        displayStates[displayID] = session.stateMachine.state

        switch action {
        case .none:
            if session.stateMachine.state.isPlaying {
                applyEffectiveRate(for: displayID)
            }

        case .pauseAndScheduleSnapshot(let delay):
            session.engine?.pause()
            scheduleExtendedPauseSnapshot(for: displayID, delay: delay)

        case .captureSnapshotAndTeardown:
            session.extendedPauseTask?.cancel()
            session.extendedPauseTask = nil
            captureSnapshotAndTeardown(for: displayID)

        case .resumeWarmEngine:
            session.extendedPauseTask?.cancel()
            session.extendedPauseTask = nil
            if session.engine != nil {
                let rate = effectiveRate(for: displayID)
                session.engine?.resume(atRate: rate)
            } else if config.displayConfig(for: displayID).hasActiveSource {
                startOrReloadEngine(for: displayID)
            }

        case .recreateEngineAndPlay:
            session.extendedPauseTask?.cancel()
            session.extendedPauseTask = nil
            if config.displayConfig(for: displayID).hasActiveSource {
                startOrReloadEngine(for: displayID)
            } else {
                windowManager.window(for: displayID)?.clearSnapshot()
            }
        }
    }

    private func computePauseReasons(for displayID: CGDirectDisplayID) -> PauseReasons {
        var reasons: PauseReasons = []

        if config.isGloballyPaused {
            reasons.insert(.userPaused)
        }
        if powerState.isScreenAsleep {
            reasons.insert(.screenAsleep)
        }
        if config.pauseOnBattery && powerState.isOnBattery {
            reasons.insert(.onBattery)
        }
        if config.pauseOnLowPowerMode && powerState.isLowPowerMode {
            reasons.insert(.lowPowerMode)
        }
        if thermalLevel == .seriousOrCritical {
            reasons.insert(.thermalCritical)
        }

        if let occlusion = latestOcclusion.perDisplay[displayID] {
            if config.pauseOnFullscreen && occlusion.isFullscreenActive {
                reasons.insert(.fullscreenSpace)
            }
            if config.pauseOnOcclusion && occlusion.isOccluded {
                reasons.insert(.occluded)
            }
        }

        if displays.count > 1 && config.secondaryDisplayPolicy == .pause && !isActiveDisplay(displayID) {
            reasons.insert(.secondaryDisplayPaused)
        }

        return reasons
    }

    private func isActiveDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        if let activeID = latestOcclusion.activeDisplayID {
            return activeID == displayID
        }
        return displays.first(where: { $0.id == displayID })?.isPrimary ?? true
    }

    private func effectiveRate(for displayID: CGDirectDisplayID) -> Float {
        let baseRate = config.displayConfig(for: displayID).playbackRate
        return PlaybackStateMachine.effectivePlaybackRate(
            baseRate: baseRate,
            thermalLevel: thermalLevel,
            isPrimaryOrActiveDisplay: displays.count <= 1 || isActiveDisplay(displayID),
            secondaryPolicy: config.secondaryDisplayPolicy
        )
    }

    private func applyEffectiveRate(for displayID: CGDirectDisplayID) {
        guard let session = sessions[displayID], session.stateMachine.state.isPlaying else { return }
        let rate = effectiveRate(for: displayID)
        if rate > 0 {
            session.engine?.setPlaybackRate(rate)
        }
    }

    // MARK: - Engine Lifecycle & Snapshot Teardown

    private func startOrReloadEngine(for displayID: CGDirectDisplayID) {
        guard let session = sessions[displayID],
              let window = windowManager.window(for: displayID) else { return }

        let displayConfig = config.displayConfig(for: displayID)
        let resolvedURL: URL?
        let engine: any WallpaperEngine

        switch displayConfig.kind {
        case .video:
            resolvedURL = displayConfig.mediaURL
            engine = VideoWallpaperEngine()
        case .scene:
            resolvedURL = displayConfig.mediaURL ?? SceneTemplates.builtInDemoURL
            engine = MetalSceneEngine()
        case .metalShader:
            resolvedURL = displayConfig.mediaURL ?? ShaderTemplates.builtInStarterURL
            engine = MetalShaderEngine()
        case .web:
            resolvedURL = displayConfig.webURL
            engine = WebWallpaperEngine()
        }

        guard let mediaURL = resolvedURL else {
            tearDownEngineAndClearSnapshot(for: displayID)
            return
        }

        session.startTask?.cancel()
        session.engine?.teardown()
        session.engine = nil
        session.activeMediaPath = mediaURL.absoluteString

        let displayInfo = displays.first(where: { $0.id == displayID })
        let backingScale = displayInfo?.backingScaleFactor ?? 2.0
        let screenFrame = displayInfo?.frame ?? window.frame
        let rate = max(0.1, effectiveRate(for: displayID))
        let renderConfig = WallpaperRenderConfiguration(
            mediaURL: mediaURL,
            fillMode: displayConfig.fillMode,
            playbackRate: rate,
            isMuted: displayConfig.isMuted,
            volume: displayConfig.volume,
            useNativeRetinaScale: displayConfig.useNativeRetinaScale,
            backingScaleFactor: backingScale,
            targetFPS: displayConfig.targetFPS,
            metalRenderScale: CGFloat(displayConfig.metalRenderScale),
            enableMouseTracking: displayConfig.enableMouseTracking,
            screenFrame: screenFrame,
            videoPostProcessURL: displayConfig.metalVideoPostProcessURL
        )

        session.engine = engine

        session.startTask = Task { @MainActor [weak self, weak session] in
            guard let self, let session else { return }
            do {
                try await engine.start(in: window.engineHostLayer, configuration: renderConfig)
                guard !Task.isCancelled, session.engine === engine else {
                    engine.teardown()
                    return
                }
                self.lastError = nil
                if let sceneEngine = engine as? MetalSceneEngine {
                    self.sceneUnsupportedFeatures[displayID] = sceneEngine.unsupportedFeatures
                } else {
                    self.sceneUnsupportedFeatures[displayID] = []
                }
                window.clearSnapshot()

                // Honor any pause state that became active while the asset was loading.
                switch session.stateMachine.state {
                case .playing:
                    engine.setPlaybackRate(self.effectiveRate(for: displayID))
                case .paused:
                    engine.pause()
                case .snapshotted:
                    self.captureSnapshotAndTeardown(for: displayID)
                }
            } catch is CancellationError {
                engine.teardown()
            } catch {
                engine.teardown()
                if session.engine === engine {
                    session.engine = nil
                }
                self.lastError = error.localizedDescription
            }
        }
    }

    private func scheduleExtendedPauseSnapshot(for displayID: CGDirectDisplayID, delay: TimeInterval) {
        guard let session = sessions[displayID] else { return }
        session.extendedPauseTask?.cancel()

        session.extendedPauseTask = Task { @MainActor [weak self, weak session] in
            let nanos = UInt64(max(0, delay) * 1_000_000_000)
            do {
                try await Task.sleep(nanoseconds: nanos)
            } catch {
                return
            }
            guard let self, let session, !Task.isCancelled else { return }
            let action = session.stateMachine.didFireExtendedPauseTimer()
            self.displayStates[displayID] = session.stateMachine.state
            if action == .captureSnapshotAndTeardown {
                self.captureSnapshotAndTeardown(for: displayID)
            }
        }
    }

    private func captureSnapshotAndTeardown(for displayID: CGDirectDisplayID) {
        guard let session = sessions[displayID],
              let window = windowManager.window(for: displayID) else { return }

        session.startTask?.cancel()
        session.startTask = nil

        guard let engine = session.engine else { return }
        let fillMode = config.displayConfig(for: displayID).fillMode

        Task { @MainActor [weak session, weak window] in
            let snapshot = await engine.captureSnapshot()
            // Only show snapshot and tear down if still in snapshotted state.
            guard let session, session.stateMachine.state.isSnapshotted else { return }
            if let snapshot, let window {
                window.showSnapshot(snapshot, contentsGravity: Self.contentsGravity(for: fillMode))
            }
            engine.teardown()
            if session.engine === engine {
                session.engine = nil
            }
        }
    }

    private func tearDownEngineAndClearSnapshot(for displayID: CGDirectDisplayID) {
        guard let session = sessions[displayID] else { return }
        session.extendedPauseTask?.cancel()
        session.extendedPauseTask = nil
        session.startTask?.cancel()
        session.startTask = nil
        session.engine?.teardown()
        session.engine = nil
        session.activeMediaPath = nil
        windowManager.window(for: displayID)?.clearSnapshot()
    }

    private static func contentsGravity(for fillMode: WallpaperFillMode) -> CALayerContentsGravity {
        switch fillMode {
        case .fill: return .resizeAspectFill
        case .fit: return .resizeAspect
        case .stretch: return .resize
        }
    }
}
