import AppKit
import Foundation

/// The operating-system edges used during a fresh start. Tests supply a
/// synthetic foreground app, preferences and tap without acquiring any grants.
struct ResidentLifecycleEnvironment: Sendable {
    let installDesktopServices: Bool
    let settings: @Sendable () -> ResidentSettingsSnapshot
    let frontmost: @MainActor @Sendable () -> ProjectionApplication?
    let startTap: @Sendable (ResidentInput) -> Bool
    let mayListen: @Sendable () -> Bool

    static let live = Self(
        installDesktopServices: true,
        settings: { ResidentSettingsStore.read(path: ResidentSettingsStore.defaultPath()) },
        frontmost: {
            NSWorkspace.shared.frontmostApplication.map {
                ProjectionApplication(pid: $0.processIdentifier, name: $0.localizedName ?? "")
            }
        },
        startTap: { $0.start() },
        mayListen: { CGPreflightListenEventAccess() })
}
