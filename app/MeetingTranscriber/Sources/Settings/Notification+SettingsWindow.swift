import AppKit

extension Notification {
    /// The scene id the app opens the Settings window under.
    static let settingsWindowID = "settings"

    /// True for an `NSWindow.willCloseNotification` of the Settings window.
    /// Closing it only hides it, so neither a focus change nor `onDisappear`
    /// reaches its fields, and every window of the app posts this notification:
    /// the draft owners check for the Settings window here, in one place.
    ///
    /// `willCloseNotification` is posted on the main thread; `assumeIsolated`
    /// states that for toolchains whose SDK marks `NSWindow.identifier`
    /// main-actor isolated (Xcode 26).
    var closesSettingsWindow: Bool {
        guard let window = object as? NSWindow else { return false }
        return MainActor.assumeIsolated { window.identifier?.rawValue == Self.settingsWindowID }
    }
}
