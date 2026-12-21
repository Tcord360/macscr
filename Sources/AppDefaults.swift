import Foundation

/// Where macscr keeps its settings, and the name it shows in messages.
///
/// The app uses its own preferences. The MacMod's plug-in (see macmod/) points `store` at
/// macscr's preferences file, so the app and the plug-in share one set of settings.
enum AppDefaults {
    static var store: UserDefaults = .standard

    /// "macscr" in the app, "MacMod's" when running as a MacMod's plug-in.
    static var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "macscr"
    }
}
