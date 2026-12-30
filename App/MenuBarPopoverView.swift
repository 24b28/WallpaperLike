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
        .frame(width: 340)
        .onAppear {
            if selectedDisplayID == nil {
                selectedDisplayID = coordinator.displays.first?.id
            }
            launchAtLoginEnabled = LaunchAtLogin.isEnabled
            refreshThumbnail()
        }
        .onChange(of: selectedDisplayID) { _, _ in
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

                // Thumbnail + wallpaper picker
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

                        Text(lifecycleLabel(lifecycle))
                            .font(.caption2)
                            .foregroundStyle(.secondary)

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

                // Fill mode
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

                // Playback rate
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

                // Audio mute & volume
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

                // Optional dimming overlay (0% keeps window strictly opaque)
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

                Toggle("Native Retina Scale (Higher GPU cost)", isOn: Binding(
                    get: { displayConfig.useNativeRetinaScale },
                    set: { newValue in
                        coordinator.updateDisplayConfig(for: display.id) { $0.useNativeRetinaScale = newValue }
                    }
                ))
                .toggleStyle(.checkbox)
                .font(.caption)
            }
        } else {
            Text("No displays detected.")
                .font(.caption)
                .foregroundStyle(.secondary)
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

    private func refreshThumbnail() {
        guard let displayID = activeDisplay?.id,
              let url = coordinator.config.displayConfig(for: displayID).mediaURL else {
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
