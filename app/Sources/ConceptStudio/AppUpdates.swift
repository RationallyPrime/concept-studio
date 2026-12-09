import SwiftUI

#if SparkleUpdates && DEBUG
    #error("SparkleUpdates requires a Developer ID release build")
#elseif SparkleUpdates
    import Sparkle

    @MainActor
    private final class AppUpdates: ObservableObject {
        static let shared = AppUpdates()

        /// The standard driver presents release notes and requests an ordinary AppKit quit
        /// on relaunch. StudioAppDelegate handles that request, including rental cancellation.
        let controller = SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil
        )
        @Published private(set) var canCheck = false
        @Published private(set) var automaticChecks = false

        private init() {
            let updater = controller.updater
            updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
            updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automaticChecks)
        }
    }

    struct AppUpdateCommands: Commands {
        var body: some Commands {
            CommandGroup(after: .appInfo) { CheckForUpdatesButton() }
        }
    }

    /// A view, because a menu item only follows an observed object from inside one.
    private struct CheckForUpdatesButton: View {
        @ObservedObject private var updates = AppUpdates.shared

        var body: some View {
            Button("Check for Updates…") { updates.controller.checkForUpdates(nil) }
                .disabled(!updates.canCheck)
        }
    }

    struct AppUpdateSettings: View {
        @ObservedObject private var updates = AppUpdates.shared

        var body: some View {
            StudioSection(title: "App updates") {
                Toggle("Automatically check for updates each day", isOn: Binding(
                    get: { updates.automaticChecks },
                    set: { updates.controller.updater.automaticallyChecksForUpdates = $0 }
                ))
                .toggleStyle(.switch).tint(StudioStyle.accent)
            }
            Divider()
        }
    }
#else
    typealias AppUpdateCommands = EmptyCommands
    typealias AppUpdateSettings = EmptyView
#endif
