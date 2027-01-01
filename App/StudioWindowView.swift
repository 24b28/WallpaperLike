import AppKit
import CoreGraphics
import SwiftUI
import UniformTypeIdentifiers
import WallpaperLikeCore
import WallpaperLikeEngines

enum StudioSection: String, CaseIterable, Identifiable {
    case wallpaper
    case smartPause
    case system

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wallpaper: return "Wallpaper"
        case .smartPause: return "Smart Pause"
        case .system: return "System"
        }
    }

    var icon: String {
        switch self {
        case .wallpaper: return "sparkles.tv"
        case .smartPause: return "leaf"
        case .system: return "gearshape"
        }
    }
}

/// Native macOS Liquid Glass desktop window for WallpaperLike.
struct StudioWindowView: View {
    @ObservedObject var coordinator: WallpaperCoordinator
    let onQuit: () -> Void

    @State private var selectedSection: StudioSection = .wallpaper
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
        ZStack {
            WindowVibrancyBackground(material: .underWindowBackground, blendingMode: .behindWindow)
                .ignoresSafeArea()

            HStack(spacing: 0) {
                sidebar
                    .frame(width: 224)

                Divider()
                    .opacity(0.35)

                detailPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 760, minHeight: 500)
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

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            // App title & global pause
            VStack(alignment: .leading, spacing: 10) {
                Text("WallpaperLike")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)

                Button {
                    coordinator.toggleGlobalPause()
                } label: {
                    Label(
                        coordinator.config.isGloballyPaused ? "Resume All" : "Pause All",
                        systemImage: coordinator.config.isGloballyPaused ? "play.fill" : "pause.fill"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
            }

            // Navigation
            VStack(alignment: .leading, spacing: 2) {
                ForEach(StudioSection.allCases) { section in
                    sidebarItem(section)
                }
            }

            Divider()
                .opacity(0.35)

            // Displays
            VStack(alignment: .leading, spacing: 6) {
                Text("Displays")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)

                if coordinator.displays.isEmpty {
                    Text("No displays detected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                } else {
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 3) {
                            ForEach(coordinator.displays) { display in
                                displayRow(display)
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)

            Divider()
                .opacity(0.35)

            // Compact Footer
            HStack {
                HStack(spacing: 5) {
                    Image(systemName: coordinator.powerState.isOnBattery ? "battery.75" : "bolt.fill")
                        .font(.system(size: 10))
                    Text(coordinator.powerState.isOnBattery ? "Battery" : "AC")
                        .font(.system(size: 11))
                }
                .foregroundStyle(.secondary)

                Spacer()

                Button("Quit") {
                    onQuit()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.red)
                .padding(.horizontal, 10)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.red.opacity(0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.red.opacity(0.75), lineWidth: 1)
                )
            }
            .padding(.horizontal, 4)
        }
        .padding(.top, 38) // Space for native macOS traffic lights
        .padding(.horizontal, 12)
        .padding(.bottom, 14)
        .background(
            WindowVibrancyBackground(material: .sidebar, blendingMode: .behindWindow)
                .ignoresSafeArea()
        )
    }

    private func sidebarItem(_ section: StudioSection) -> some View {
        let isSelected = selectedSection == section
        return Button {
            selectedSection = section
        } label: {
            HStack(spacing: 8) {
                Image(systemName: section.icon)
                    .font(.system(size: 13))
                    .frame(width: 18)
                Text(section.title)
                    .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.18) : .clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(
                                isSelected ? Color.accentColor.opacity(0.35) : .clear,
                                lineWidth: 0.6
                            )
                    )
            )
            .foregroundStyle(isSelected ? Color.accentColor : .primary)
        }
        .buttonStyle(.plain)
    }

    private func displayRow(_ display: ConnectedDisplayInfo) -> some View {
        let isSelected = activeDisplay?.id == display.id
        let lifecycle = coordinator.displayStates[display.id] ?? .playing
        return Button {
            selectedDisplayID = display.id
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "display")
                    .font(.system(size: 12))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)

                VStack(alignment: .leading, spacing: 1) {
                    Text(display.name)
                        .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("\(Int(display.frame.width))×\(Int(display.frame.height))\(display.isPrimary ? " • Primary" : "")")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Circle()
                    .fill(pillTone(for: lifecycle).color)
                    .frame(width: 7, height: 7)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Color.primary.opacity(0.08) : .clear)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Detail Pane

    private var detailPane: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 16) {
                switch selectedSection {
                case .wallpaper:
                    wallpaperSection
                case .smartPause:
                    smartPauseSection
                case .system:
                    systemSection
                }
            }
            .padding(.top, 34)
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
    }

    // MARK: - Wallpaper Section

    @ViewBuilder
    private var wallpaperSection: some View {
        if let display = activeDisplay {
            let displayConfig = coordinator.config.displayConfig(for: display.id)
            let lifecycle = coordinator.displayStates[display.id] ?? .playing

            // Header
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(display.name)
                        .font(.system(size: 20, weight: .semibold))
                    Text("\(Int(display.frame.width))×\(Int(display.frame.height)) @ \(Int(display.backingScaleFactor))x")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                GlassStatusPill(label: lifecycleLabel(lifecycle), tone: pillTone(for: lifecycle))
            }

            // Preview + Engine Card
            GlassCard {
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
                .labelsHidden()

                previewStage(for: displayConfig)

                sourceControls(for: display, config: displayConfig)

                if let error = coordinator.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                if displayConfig.kind == .scene,
                   let unsupported = coordinator.sceneUnsupportedFeatures[display.id],
                   !unsupported.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle")
                            .foregroundStyle(.secondary)
                        Text("Skipped scene features: \(unsupported.joined(separator: ", "))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // Playback & Visuals Card
            GlassCard {
                Text("Playback & Appearance")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)

                switch displayConfig.kind {
                case .video:
                    SettingsRow("Fill Mode") {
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
                        .labelsHidden()
                        .frame(width: 200)
                    }
                    Divider().opacity(0.3)
                    playbackRateRow(for: display, config: displayConfig)

                case .scene:
                    SettingsRow("Fill Mode") {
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
                        .labelsHidden()
                        .frame(width: 200)
                    }
                    Divider().opacity(0.3)
                    SettingsRow("Target Frame Rate") {
                        fpsPicker(for: display, config: displayConfig)
                    }
                    if !displayConfig.useNativeRetinaScale {
                        Divider().opacity(0.3)
                        SettingsRow(
                            "Scene Render Scale",
                            subtitle: String(format: "%.2fx resolution", displayConfig.metalRenderScale)
                        ) {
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
                            .frame(width: 180)
                        }
                    }
                    Divider().opacity(0.3)
                    SettingsRow(
                        "Passive Cursor Parallax",
                        subtitle: "Smooth depth parallax following cursor without blocking clicks"
                    ) {
                        Toggle("", isOn: Binding(
                            get: { displayConfig.enableMouseTracking },
                            set: { val in
                                coordinator.updateDisplayConfig(for: display.id) { $0.enableMouseTracking = val }
                            }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                    }
                    Divider().opacity(0.3)
                    playbackRateRow(for: display, config: displayConfig)

                case .metalShader:
                    SettingsRow("Target Frame Rate") {
                        fpsPicker(for: display, config: displayConfig)
                    }
                    if !displayConfig.useNativeRetinaScale {
                        Divider().opacity(0.3)
                        SettingsRow(
                            "Metal Render Scale",
                            subtitle: String(format: "%.2fx resolution", displayConfig.metalRenderScale)
                        ) {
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
                            .frame(width: 180)
                        }
                    }
                    Divider().opacity(0.3)
                    SettingsRow(
                        "Passive Cursor Tracking",
                        subtitle: "Feeds normalized cursor coordinates without blocking desktop clicks"
                    ) {
                        Toggle("", isOn: Binding(
                            get: { displayConfig.enableMouseTracking },
                            set: { val in
                                coordinator.updateDisplayConfig(for: display.id) { $0.enableMouseTracking = val }
                            }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                    }
                    Divider().opacity(0.3)
                    playbackRateRow(for: display, config: displayConfig)

                case .web:
                    SettingsRow("rAF Frame Rate Cap") {
                        fpsPicker(for: display, config: displayConfig)
                    }
                }

                Divider().opacity(0.3)

                SettingsRow(
                    "Dimming Overlay",
                    subtitle: displayConfig.dimmingOpacity <= 0.001 ? "Off (strictly opaque compositing)" : "\(Int(displayConfig.dimmingOpacity * 100))% dark tint"
                ) {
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
                    .frame(width: 180)
                }

                if displayConfig.kind != .web {
                    Divider().opacity(0.3)
                    SettingsRow(
                        "Native Retina Scale",
                        subtitle: "Uses native display backing scale (higher GPU usage)"
                    ) {
                        Toggle("", isOn: Binding(
                            get: { displayConfig.useNativeRetinaScale },
                            set: { newValue in
                                coordinator.updateDisplayConfig(for: display.id) { $0.useNativeRetinaScale = newValue }
                            }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                    }
                }

                if displayConfig.kind != .metalShader || displayConfig.metalVideoPostProcessURL != nil {
                    Divider().opacity(0.3)
                    SettingsRow(
                        "Mute Audio",
                        subtitle: "Disables audio decoder tracks completely when muted"
                    ) {
                        Toggle("", isOn: Binding(
                            get: { displayConfig.isMuted },
                            set: { newValue in
                                coordinator.updateDisplayConfig(for: display.id) { $0.isMuted = newValue }
                            }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    if !displayConfig.isMuted {
                        Divider().opacity(0.3)
                        SettingsRow("Volume", subtitle: "\(Int(displayConfig.volume * 100))%") {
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
                            .frame(width: 180)
                        }
                    }
                }
            }
        } else {
            GlassCard {
                Text("No connected displays detected.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func previewStage(for displayConfig: DisplayWallpaperConfig) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.black.opacity(0.28))

            switch displayConfig.kind {
            case .video:
                if let previewThumbnail {
                    Image(nsImage: previewThumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .clipped()
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "film")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("Choose an .mp4 or .mov file")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

            case .scene:
                VStack(spacing: 6) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.primary)
                    Text(displayConfig.mediaURL?.lastPathComponent ?? "Built-in Alpine Dusk (2.5D Parallax Scene)")
                        .font(.callout.weight(.medium))
                    Text("Supports Workshop folders, scene.pkg, and .wlscene")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

            case .metalShader:
                VStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.primary)
                    Text(displayConfig.mediaURL?.lastPathComponent ?? "Built-in Aurora (MSL)")
                        .font(.callout.weight(.medium))
                    if let fx = displayConfig.metalVideoPostProcessURL {
                        Text("Video Post-FX: \(fx.lastPathComponent)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

            case .web:
                VStack(spacing: 6) {
                    Image(systemName: "globe")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(displayConfig.webURL?.absoluteString ?? "Enter a URL or choose a local .html file")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 16)
                }
            }
        }
        .frame(height: 170)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.2), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private func sourceControls(for display: ConnectedDisplayInfo, config displayConfig: DisplayWallpaperConfig) -> some View {
        switch displayConfig.kind {
        case .video:
            HStack(spacing: 8) {
                Button("Choose Video…") {
                    pickVideo(for: display.id)
                }
                .buttonStyle(.borderedProminent)

                if displayConfig.mediaURL != nil {
                    Button(coordinator.isTranscoding ? "Optimizing…" : "Optimize to HEVC (30fps)") {
                        coordinator.transcodeCurrentVideoToHEVC(
                            for: display.id,
                            targetFPS: 30,
                            stripAudio: displayConfig.isMuted
                        )
                    }
                    .buttonStyle(.bordered)
                    .disabled(coordinator.isTranscoding)

                    Button("Clear") {
                        coordinator.setWallpaperURL(nil, for: display.id)
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()

                if let status = coordinator.transcodeStatus {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else if let name = displayConfig.mediaURL?.lastPathComponent {
                    Text(name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

        case .scene:
            HStack(spacing: 8) {
                Button("Open Scene / Workshop Folder…") {
                    pickScene(for: display.id)
                }
                .buttonStyle(.borderedProminent)

                if displayConfig.mediaURL != nil {
                    Button("Use Built-in Scene") {
                        coordinator.setWallpaperURL(nil, for: display.id)
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()

                if let name = displayConfig.mediaURL?.lastPathComponent {
                    Text(name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

        case .metalShader:
            HStack(spacing: 8) {
                Button("Load .metal Shader…") {
                    pickMetalShader(for: display.id)
                }
                .buttonStyle(.borderedProminent)

                if displayConfig.mediaURL != nil {
                    Button("Use Built-in") {
                        coordinator.setWallpaperURL(nil, for: display.id)
                    }
                    .buttonStyle(.bordered)
                }

                Button("Video Post-FX…") {
                    pickMetalPostProcessVideo(for: display.id)
                }
                .buttonStyle(.bordered)

                if displayConfig.metalVideoPostProcessURL != nil {
                    Button("Remove Post-FX") {
                        coordinator.updateDisplayConfig(for: display.id) {
                            $0.metalVideoPostProcessPath = nil
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }

        case .web:
            HStack(spacing: 8) {
                TextField("https://… or local .html", text: $webURLDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        coordinator.setWebURLString(webURLDraft, for: display.id)
                    }

                Button("Load") {
                    coordinator.setWebURLString(webURLDraft, for: display.id)
                }
                .buttonStyle(.borderedProminent)

                Button("Choose HTML…") {
                    pickHTML(for: display.id)
                }
                .buttonStyle(.bordered)

                if displayConfig.webURL != nil {
                    Button("Clear") {
                        webURLDraft = ""
                        coordinator.setWebURLString(nil, for: display.id)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    // MARK: - Smart Pause Section

    private var smartPauseSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Smart Pause")
                .font(.system(size: 20, weight: .semibold))

            GlassCard {
                Text("Occlusion & Extended Pause")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)

                SettingsRow(
                    "Pause When Occluded (≥ 95%)",
                    subtitle: "Pauses when opaque normal-layer windows cover the display"
                ) {
                    Toggle("", isOn: Binding(
                        get: { coordinator.config.pauseOnOcclusion },
                        set: { val in coordinator.updateGlobalConfig { $0.pauseOnOcclusion = val } }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                }

                Divider().opacity(0.3)

                SettingsRow(
                    "Pause on Fullscreen Space",
                    subtitle: "Pauses automatically when an app enters fullscreen"
                ) {
                    Toggle("", isOn: Binding(
                        get: { coordinator.config.pauseOnFullscreen },
                        set: { val in coordinator.updateGlobalConfig { $0.pauseOnFullscreen = val } }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                }

                Divider().opacity(0.3)

                SettingsRow(
                    "Snapshot & Teardown Delay",
                    subtitle: "Frees decode/GPU buffers after \(Int(coordinator.config.extendedPauseSnapshotDelaySeconds))s paused"
                ) {
                    Slider(
                        value: Binding(
                            get: { coordinator.config.extendedPauseSnapshotDelaySeconds },
                            set: { val in coordinator.updateGlobalConfig { $0.extendedPauseSnapshotDelaySeconds = val } }
                        ),
                        in: 10...120,
                        step: 5
                    )
                    .frame(width: 180)
                }
            }

            GlassCard {
                Text("Power, Thermal & Displays")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)

                SettingsRow("Pause on Battery") {
                    Toggle("", isOn: Binding(
                        get: { coordinator.config.pauseOnBattery },
                        set: { val in coordinator.updateGlobalConfig { $0.pauseOnBattery = val } }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                }

                Divider().opacity(0.3)

                SettingsRow(
                    "Freeze in Low Power Mode",
                    subtitle: "Immediately snapshots and tears down live engines"
                ) {
                    Toggle("", isOn: Binding(
                        get: { coordinator.config.pauseOnLowPowerMode },
                        set: { val in coordinator.updateGlobalConfig { $0.pauseOnLowPowerMode = val } }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                }

                Divider().opacity(0.3)

                SettingsRow("Secondary Displays") {
                    Picker("Secondary Displays", selection: Binding(
                        get: { coordinator.config.secondaryDisplayPolicy },
                        set: { val in coordinator.updateGlobalConfig { $0.secondaryDisplayPolicy = val } }
                    )) {
                        ForEach(SecondaryDisplayPolicy.allCases, id: \.self) { policy in
                            Text(policy.displayName).tag(policy)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 220)
                }

                Divider().opacity(0.3)

                SettingsRow(
                    "Desktop Window Level +1",
                    subtitle: "Stacks above macOS system wallpaper while staying behind Finder icons"
                ) {
                    Toggle("", isOn: Binding(
                        get: { coordinator.config.useDesktopWindowLevelPlusOne },
                        set: { val in coordinator.updateGlobalConfig { $0.useDesktopWindowLevelPlusOne = val } }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - System Section

    private var systemSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("System")
                .font(.system(size: 20, weight: .semibold))

            GlassCard {
                Text("General")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)

                SettingsRow(
                    "Launch at Login",
                    subtitle: "Registers with macOS SMAppService (requires WallpaperLike.app)"
                ) {
                    Toggle("", isOn: Binding(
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
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                }

                if let launchAtLoginMessage {
                    Text(launchAtLoginMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Divider().opacity(0.3)

                HStack {
                    Button("Reveal config.json in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([ConfigStore().fileURL])
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button("Quit WallpaperLike") {
                        onQuit()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.red.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.red.opacity(0.75), lineWidth: 1)
                    )
                }
            }

            GlassCard {
                Text("Live Status")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)

                SettingsRow("Power Source") {
                    Text(coordinator.powerState.isOnBattery ? "Battery" : "AC Power")
                        .foregroundStyle(.secondary)
                }
                Divider().opacity(0.3)
                SettingsRow("Low Power Mode") {
                    Text(coordinator.powerState.isLowPowerMode ? "Enabled" : "Off")
                        .foregroundStyle(.secondary)
                }
                Divider().opacity(0.3)
                SettingsRow("Thermal State") {
                    Text(thermalLabel)
                        .foregroundStyle(.secondary)
                }

                if !coordinator.displays.isEmpty {
                    Divider().opacity(0.3)
                    ForEach(coordinator.displays) { display in
                        let state = coordinator.displayStates[display.id] ?? .playing
                        let cfg = coordinator.config.displayConfig(for: display.id)
                        SettingsRow(display.name, subtitle: "Display ID \(display.id) • \(cfg.kind.displayName)") {
                            GlassStatusPill(label: lifecycleLabel(state), tone: pillTone(for: state))
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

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
        .labelsHidden()
        .frame(width: 200)
    }

    private func playbackRateRow(for display: ConnectedDisplayInfo, config displayConfig: DisplayWallpaperConfig) -> some View {
        SettingsRow("Playback Rate", subtitle: String(format: "%.2fx", displayConfig.playbackRate)) {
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
            .frame(width: 180)
        }
    }

    private func pillTone(for state: PlaybackLifecycleState) -> GlassStatusPill.Tone {
        switch state {
        case .playing: return .playing
        case .paused: return .paused
        case .snapshotted: return .snapshotted
        }
    }

    private var thermalLabel: String {
        switch coordinator.thermalLevel {
        case .nominal: return "Nominal"
        case .fair: return "Fair (0.5× rate)"
        case .seriousOrCritical: return "High (Frozen)"
        }
    }

    private func lifecycleLabel(_ state: PlaybackLifecycleState) -> String {
        switch state {
        case .playing:
            return "Playing"
        case .paused(let reasons):
            return "Paused (\(reasonNames(reasons)))"
        case .snapshotted(let reasons):
            return "Snapshotted (\(reasonNames(reasons)))"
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

    private func pickScene(for displayID: CGDirectDisplayID) {
        let panel = NSOpenPanel()
        panel.title = "Choose Scene Folder, scene.pkg, project.json, or .wlscene"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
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
            let cgImage = await ThumbnailGenerator.shared.thumbnail(for: url, maxPixelSize: 640)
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
