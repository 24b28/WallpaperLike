import AppKit
import CoreGraphics
import SwiftUI
import UniformTypeIdentifiers
import WallpaperLikeCore
import WallpaperLikeEngines

struct MenuBarPopoverView: View {
    @ObservedObject var coordinator: WallpaperCoordinator
    let onQuit: () -> Void

    @State private var selectedDisplayID: CGDirectDisplayID?
    @State private var previewThumbnail: NSImage?
    @State private var webURLDraft: String = ""
    @State private var launchAtLoginEnabled: Bool = LaunchAtLogin.isEnabled
    @State private var launchAtLoginMessage: String?

    private var activeDisplay: ConnectedDisplayInfo? {
        if let selectedDisplayID,
           let match = coordinator.displays.first(where: { $0.id == selectedDisplayID }) {
            return match
        }
        return coordinator.displays.first
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                headerSection
                Divider()
                displaySection
                Divider()
                policiesSection
                Divider()
                footerSection
            }
            .padding(14)
        }
        .frame(width: 350)
        .onAppear {
            if selectedDisplayID == nil {
                selectedDisplayID = coordinator.displays.first?.id
            }
            launchAtLoginEnabled = LaunchAtLogin.isEnabled
            syncDrafts()
            refreshThumbnail()
        }
        .onChange(of: selectedDisplayID) { _, _ in
            syncDrafts()
            refreshThumbnail()
        }
        .onChange(of: coordinator.config) { _, _ in
            refreshThumbnail()
        }
    }

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("WallpaperLike")
                    .font(.headline)
                Text(statusSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(coordinator.config.isGloballyPaused ? "Resume" : "Pause") {
                coordinator.toggleGlobalPause()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
    }

    @ViewBuilder
    private var displaySection: some View {
        if let display = activeDisplay {
            let displayConfig = coordinator.config.displayConfig(for: display.id)
            let lifecycle = coordinator.displayStates[display.id] ?? .playing

            VStack(alignment: .leading, spacing: 10) {
                if coordinator.displays.count > 1 {
                    Picker("Display", selection: Binding(
                        get: { display.id },
                        set: { selectedDisplayID = $0 }
                    )) {
                        ForEach(coordinator.displays) { item in
                            Text(item.isPrimary ? "\(item.name) (Primary)" : item.name)
                                .tag(item.id)
                        }
                    }
                    .pickerStyle(.menu)
                } else {
                    Text(display.name)
                        .font(.subheadline.weight(.medium))
                }

                // Engine selector (Phase 1 Video, Phase 2 Metal / Web)
                Picker("Engine", selection: Binding(
                    get: { displayConfig.kind },
                    set: { newKind in
                        coordinator.updateDisplayConfig(for: display.id) { $0.kind = newKind }
                    }
                )) {
                    ForEach(WallpaperKind.allCases, id: \.self) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .pickerStyle(.segmented)

                Text(lifecycleLabel(lifecycle))
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                switch displayConfig.kind {
                case .video:
                    videoControls(for: display, config: displayConfig)
                case .metalShader:
                    metalControls(for: display, config: displayConfig)
                case .web:
                    webControls(for: display, config: displayConfig)
                }

                // Shared dimming overlay (0% keeps window strictly opaque)
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Dimming Overlay")
                            .font(.caption)
                        Spacer()
                        Text(displayConfig.dimmingOpacity <= 0.001 ? "Off (Opaque)" : "\(Int(displayConfig.dimmingOpacity * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { displayConfig.dimmingOpacity },
                            set: { newValue in
                                coordinator.updateDisplayConfig(for: display.id) { $0.dimmingOpacity = newValue }
                            }
                        ),
                        in: 0.0...0.75,
                        step: 0.05
                    )
                }

                if displayConfig.kind != .web {
                    Toggle("Native Retina Scale (Higher GPU cost)", isOn: Binding(
                        get: { displayConfig.useNativeRetinaScale },
                        set: { newValue in
                            coordinator.updateDisplayConfig(for: display.id) { $0.useNativeRetinaScale = newValue }
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .font(.caption)
                }
            }
        } else {
            Text("No displays detected.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func videoControls(for display: ConnectedDisplayInfo, config displayConfig: DisplayWallpaperConfig) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.black.opacity(0.85))
                if let previewThumbnail {
                    Image(nsImage: previewThumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .clipped()
                } else {
                    Image(systemName: "film")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 84, height: 50)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 4) {
                Text(displayConfig.mediaURL?.lastPathComponent ?? "No wallpaper selected")
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 6) {
                    Button("Choose Video…") {
                        pickVideo(for: display.id)
                    }
                    .controlSize(.small)

                    if displayConfig.mediaURL != nil {
                        Button("Clear") {
                            coordinator.setWallpaperURL(nil, for: display.id)
                        }
                        .controlSize(.small)
                    }
                }
            }
        }

        if displayConfig.mediaURL != nil {
            HStack(spacing: 8) {
                Button(coordinator.isTranscoding ? "Optimizing…" : "Optimize to HEVC (30fps)") {
                    coordinator.transcodeCurrentVideoToHEVC(
                        for: display.id,
                        targetFPS: 30,
                        stripAudio: displayConfig.isMuted
                    )
                }
                .controlSize(.small)
                .disabled(coordinator.isTranscoding)

                if let status = coordinator.transcodeStatus {
                    Text(status)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }

        Picker("Fill Mode", selection: Binding(
            get: { displayConfig.fillMode },
            set: { newValue in
                coordinator.updateDisplayConfig(for: display.id) { $0.fillMode = newValue }
            }
        )) {
            ForEach(WallpaperFillMode.allCases, id: \.self) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .pickerStyle(.segmented)

        playbackRateSlider(for: display, config: displayConfig)
        audioControls(for: display, config: displayConfig)
    }

    @ViewBuilder
    private func metalControls(for display: ConnectedDisplayInfo, config displayConfig: DisplayWallpaperConfig) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(displayConfig.mediaURL?.lastPathComponent ?? "Built-in Aurora (MSL)")
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Custom .metal…") {
                    pickMetalShader(for: display.id)
                }
                .controlSize(.small)
                if displayConfig.mediaURL != nil {
                    Button("Built-in") {
                        coordinator.setWallpaperURL(nil, for: display.id)
                    }
                    .controlSize(.small)
                }
            }

            HStack(spacing: 6) {
                Text("Video Post-FX:")
                    .font(.caption)
                Text(displayConfig.metalVideoPostProcessURL?.lastPathComponent ?? "None")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Video…") {
                    pickMetalPostProcessVideo(for: display.id)
                }
                .controlSize(.small)
                if displayConfig.metalVideoPostProcessURL != nil {
                    Button("×") {
                        coordinator.updateDisplayConfig(for: display.id) {
                            $0.metalVideoPostProcessPath = nil
                        }
                    }
                    .controlSize(.small)
                }
            }

            fpsPicker(for: display, config: displayConfig)

            if !displayConfig.useNativeRetinaScale {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Metal Render Scale")
                            .font(.caption)
                        Spacer()
                        Text(String(format: "%.2fx", displayConfig.metalRenderScale))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { displayConfig.metalRenderScale },
                            set: { val in
                                coordinator.updateDisplayConfig(for: display.id) { $0.metalRenderScale = val }
                            }
                        ),
                        in: 0.5...1.0,
                        step: 0.05
                    )
                }
            }

            Toggle("Passive Cursor Tracking", isOn: Binding(
                get: { displayConfig.enableMouseTracking },
                set: { val in
                    coordinator.updateDisplayConfig(for: display.id) { $0.enableMouseTracking = val }
                }
            ))
            .toggleStyle(.checkbox)
            .font(.caption)

            playbackRateSlider(for: display, config: displayConfig)
        }
    }

    @ViewBuilder
    private func webControls(for display: ConnectedDisplayInfo, config displayConfig: DisplayWallpaperConfig) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                TextField("https://… or local .html", text: $webURLDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .onSubmit {
                        coordinator.setWebURLString(webURLDraft, for: display.id)
                    }
                Button("Load") {
                    coordinator.setWebURLString(webURLDraft, for: display.id)
                }
                .controlSize(.small)
            }

            HStack(spacing: 6) {
                Button("Choose HTML…") {
                    pickHTML(for: display.id)
                }
                .controlSize(.small)
                if displayConfig.webURL != nil {
                    Button("Clear") {
                        webURLDraft = ""
                        coordinator.setWebURLString(nil, for: display.id)
                    }
                    .controlSize(.small)
                }
            }

            fpsPicker(for: display, config: displayConfig)
            audioControls(for: display, config: displayConfig)
        }
    }

    private func fpsPicker(for display: ConnectedDisplayInfo, config displayConfig: DisplayWallpaperConfig) -> some View {
        Picker("Target FPS", selection: Binding(
            get: { Int(displayConfig.targetFPS.rounded()) },
            set: { newFPS in
                coordinator.updateDisplayConfig(for: display.id) { $0.targetFPS = Float(newFPS) }
            }
        )) {
            Text("24 fps").tag(24)
            Text("30 fps").tag(30)
            Text("60 fps").tag(60)
        }
        .pickerStyle(.segmented)
    }

    private func playbackRateSlider(for display: ConnectedDisplayInfo, config displayConfig: DisplayWallpaperConfig) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Playback Rate")
                    .font(.caption)
                Spacer()
                Text(String(format: "%.2fx", displayConfig.playbackRate))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(
                value: Binding(
                    get: { Double(displayConfig.playbackRate) },
                    set: { newValue in
                        coordinator.updateDisplayConfig(for: display.id) {
                            $0.playbackRate = Float(newValue)
                        }
                    }
                ),
                in: 0.25...2.0,
                step: 0.05
            )
        }
    }

    private func audioControls(for display: ConnectedDisplayInfo, config displayConfig: DisplayWallpaperConfig) -> some View {
        HStack {
            Toggle("Mute Audio", isOn: Binding(
                get: { displayConfig.isMuted },
                set: { newValue in
                    coordinator.updateDisplayConfig(for: display.id) { $0.isMuted = newValue }
                }
            ))
            .toggleStyle(.checkbox)
            .font(.caption)

            Spacer()

            if !displayConfig.isMuted {
                Slider(
                    value: Binding(
                        get: { Double(displayConfig.volume) },
                        set: { newValue in
                            coordinator.updateDisplayConfig(for: display.id) {
                                $0.volume = Float(newValue)
                            }
                        }
                    ),
                    in: 0.0...1.0
                )
                .frame(width: 110)
            }
        }
    }

    private var policiesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Smart Pause & Power")
                .font(.subheadline.weight(.medium))

            Toggle("Pause when occluded (>= 95%)", isOn: Binding(
                get: { coordinator.config.pauseOnOcclusion },
                set: { val in coordinator.updateGlobalConfig { $0.pauseOnOcclusion = val } }
            ))
            .toggleStyle(.checkbox)
            .font(.caption)

            Toggle("Pause on Fullscreen Space", isOn: Binding(
                get: { coordinator.config.pauseOnFullscreen },
                set: { val in coordinator.updateGlobalConfig { $0.pauseOnFullscreen = val } }
            ))
            .toggleStyle(.checkbox)
            .font(.caption)

            Toggle("Pause on Battery", isOn: Binding(
                get: { coordinator.config.pauseOnBattery },
                set: { val in coordinator.updateGlobalConfig { $0.pauseOnBattery = val } }
            ))
            .toggleStyle(.checkbox)
            .font(.caption)

            Toggle("Freeze in Low Power Mode", isOn: Binding(
                get: { coordinator.config.pauseOnLowPowerMode },
                set: { val in coordinator.updateGlobalConfig { $0.pauseOnLowPowerMode = val } }
            ))
            .toggleStyle(.checkbox)
            .font(.caption)

            if coordinator.displays.count > 1 {
                Picker("Secondary Displays", selection: Binding(
                    get: { coordinator.config.secondaryDisplayPolicy },
                    set: { val in coordinator.updateGlobalConfig { $0.secondaryDisplayPolicy = val } }
                )) {
                    ForEach(SecondaryDisplayPolicy.allCases, id: \.self) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }
                .font(.caption)
            }

            Toggle("Desktop Level +1 (Debug Stacking)", isOn: Binding(
                get: { coordinator.config.useDesktopWindowLevelPlusOne },
                set: { val in coordinator.updateGlobalConfig { $0.useDesktopWindowLevelPlusOne = val } }
            ))
            .toggleStyle(.checkbox)
            .font(.caption)

            if let error = coordinator.lastError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
    }

    private var footerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle("Launch at Login", isOn: Binding(
                    get: { launchAtLoginEnabled },
                    set: { newValue in
                        if let errorMessage = LaunchAtLogin.setEnabled(newValue) {
                            launchAtLoginMessage = errorMessage
                            launchAtLoginEnabled = LaunchAtLogin.isEnabled
                        } else {
                            launchAtLoginMessage = nil
                            launchAtLoginEnabled = newValue
                        }
                    }
                ))
                .toggleStyle(.checkbox)
                .font(.caption)

                Spacer()

                Button("Quit") {
                    onQuit()
                }
                .controlSize(.small)
            }

            if let launchAtLoginMessage {
                Text(launchAtLoginMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var statusSummary: String {
        var parts: [String] = []
        if coordinator.powerState.isOnBattery { parts.append("Battery") }
        if coordinator.powerState.isLowPowerMode { parts.append("Low Power") }
        switch coordinator.thermalLevel {
        case .nominal: break
        case .fair: parts.append("Thermal: Fair")
        case .seriousOrCritical: parts.append("Thermal: High")
        }
        return parts.isEmpty ? "Running • Nominal" : parts.joined(separator: " • ")
    }

    private func lifecycleLabel(_ state: PlaybackLifecycleState) -> String {
        switch state {
        case .playing:
            return "State: Playing"
        case .paused(let reasons):
            return "State: Paused (\(reasonNames(reasons)))"
        case .snapshotted(let reasons):
            return "State: Snapshotted (\(reasonNames(reasons)))"
        }
    }

    private func reasonNames(_ reasons: PauseReasons) -> String {
        var names: [String] = []
        if reasons.contains(.userPaused) { names.append("User") }
        if reasons.contains(.fullscreenSpace) { names.append("Fullscreen") }
        if reasons.contains(.occluded) { names.append("Occluded") }
        if reasons.contains(.screenAsleep) { names.append("Sleep") }
        if reasons.contains(.onBattery) { names.append("Battery") }
        if reasons.contains(.lowPowerMode) { names.append("Low Power") }
        if reasons.contains(.thermalCritical) { names.append("Thermal") }
        if reasons.contains(.secondaryDisplayPaused) { names.append("Secondary") }
        return names.isEmpty ? "Idle" : names.joined(separator: ", ")
    }

    private func syncDrafts() {
        guard let displayID = activeDisplay?.id else { return }
        webURLDraft = coordinator.config.displayConfig(for: displayID).webURLString ?? ""
    }

    private func pickVideo(for displayID: CGDirectDisplayID) {
        let panel = NSOpenPanel()
        panel.title = "Choose Wallpaper Video"
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            coordinator.setWallpaperURL(url, for: displayID)
        }
    }

    private func pickMetalShader(for displayID: CGDirectDisplayID) {
        let panel = NSOpenPanel()
        panel.title = "Choose Metal Shader (.metal)"
        if let metalType = UTType(filenameExtension: "metal") {
            panel.allowedContentTypes = [metalType]
        }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            coordinator.setWallpaperURL(url, for: displayID)
        }
    }

    private func pickMetalPostProcessVideo(for displayID: CGDirectDisplayID) {
        let panel = NSOpenPanel()
        panel.title = "Choose Video for Metal Post-Processing"
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            coordinator.updateDisplayConfig(for: displayID) {
                $0.metalVideoPostProcessPath = url.path
            }
        }
    }

    private func pickHTML(for displayID: CGDirectDisplayID) {
        let panel = NSOpenPanel()
        panel.title = "Choose Local HTML Wallpaper"
        panel.allowedContentTypes = [.html]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            webURLDraft = url.path
            coordinator.setWebURLString(url.path, for: displayID)
        }
    }

    private func refreshThumbnail() {
        guard let displayID = activeDisplay?.id else {
            previewThumbnail = nil
            return
        }
        let displayConfig = coordinator.config.displayConfig(for: displayID)
        guard displayConfig.kind == .video, let url = displayConfig.mediaURL else {
            previewThumbnail = nil
            return
        }
        Task {
            let cgImage = await ThumbnailGenerator.shared.thumbnail(for: url, maxPixelSize: 240)
            await MainActor.run {
                if let cgImage {
                    previewThumbnail = NSImage(
                        cgImage: cgImage,
                        size: NSSize(width: cgImage.width, height: cgImage.height)
                    )
                } else {
                    previewThumbnail = nil
                }
            }
        }
    }
}
