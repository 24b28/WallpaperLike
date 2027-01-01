import AppKit
import ServiceManagement
import SwiftUI
import WallpaperLikeCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem?
    private var studioWindow: NSWindow?
    private let coordinator = WallpaperCoordinator()

    func applicationDidFinishLaunching(_ notification: Notification) {
        coordinator.start()
        setupStatusBar()
        showStudioWindow()
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showStudioWindow()
        return true
    }

    private func setupStatusBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(
                systemSymbolName: "sparkles.tv",
                accessibilityDescription: "WallpaperLike"
            )
            button.image?.isTemplate = true
            button.action = #selector(handleStatusBarClick(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
    }

    @objc private func handleStatusBarClick(_ sender: AnyObject?) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp {
            showQuickMenu()
        } else {
            toggleStudioWindow()
        }
    }

    private func showQuickMenu() {
        guard let statusItem else { return }
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Open WallpaperLike Studio", action: #selector(openStudioFromMenu), keyEquivalent: ""))
        let pauseTitle = coordinator.config.isGloballyPaused ? "Resume Wallpapers" : "Pause Wallpapers"
        menu.addItem(NSMenuItem(title: pauseTitle, action: #selector(togglePauseFromMenu), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit WallpaperLike", action: #selector(quitFromMenu), keyEquivalent: "q"))

        for item in menu.items {
            item.target = self
        }

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func openStudioFromMenu() {
        showStudioWindow()
    }

    @objc private func togglePauseFromMenu() {
        coordinator.toggleGlobalPause()
    }

    @objc private func quitFromMenu() {
        NSApp.terminate(nil)
    }

    private func toggleStudioWindow() {
        if let window = studioWindow, window.isVisible && NSApp.isActive {
            window.orderOut(nil)
        } else {
            showStudioWindow()
        }
    }

    private func showStudioWindow() {
        let window: NSWindow
        if let existing = studioWindow {
            window = existing
        } else {
            let created = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 860, height: 580),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            created.title = "WallpaperLike"
            created.titleVisibility = .hidden
            created.titlebarAppearsTransparent = true
            created.isMovableByWindowBackground = true
            created.isReleasedWhenClosed = false
            created.minSize = NSSize(width: 760, height: 500)
            created.isOpaque = false
            created.backgroundColor = .clear
            created.delegate = self

            let hosting = NSHostingController(
                rootView: StudioWindowView(
                    coordinator: coordinator,
                    onQuit: { NSApp.terminate(nil) }
                )
            )
            created.contentViewController = hosting
            created.center()

            studioWindow = created
            window = created
        }

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // Closing the Studio window hides it instead of terminating, keeping wallpapers running quietly in the menu bar.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }
}

/// Thin wrapper around `SMAppService.mainApp` for Launch at Login.
@MainActor
enum LaunchAtLogin {
    static var isAvailable: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    static var isEnabled: Bool {
        guard isAvailable else { return false }
        return SMAppService.mainApp.status == .enabled
    }

    static func setEnabled(_ enabled: Bool) -> String? {
        guard isAvailable else {
            return "Launch at Login requires running from WallpaperLike.app."
        }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
