import AppKit
import Foundation

@main
@MainActor
enum WallpaperLikeMain {
    static func main() {
        let app = NSApplication.shared
        // Enforce menu-bar-only agent behavior even when launched directly via `swift run`.
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
