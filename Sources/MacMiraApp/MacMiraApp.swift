import SwiftUI
import AppKit

@main
struct MacMiraApp: App {
    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup("MacMira") {
            ContentView()
                .frame(minWidth: 520, minHeight: 540)
        }
        .windowResizability(.contentMinSize)
    }
}
