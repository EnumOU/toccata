import Foundation

/// Stable WidgetKit identifiers shared between the main app and the `ToccataWidget` extension.
public enum NowPlayingWidgetKind {
    /// Widget kind string registered by `NowPlayingWidget` and reloaded via `WidgetCenter`.
    public static let nowPlaying = "app.toccata.widget.now-playing"
}

/// Resolves the shared App Group storage directory for system media and widget state.
///
/// Both the host app (`Toccata`) and widget extension (`ToccataWidget`) read the App Group
/// identifier from the `Info.plist` key `ToccataAppGroupIdentifier`. Tests inject an explicit
/// temporary directory URL instead of relying on host entitlements.
public enum SystemMediaSharedContainer {
    /// `Info.plist` key containing the shared App Group identifier configured by the Xcode targets.
    public static let appGroupInfoPlistKey = "ToccataAppGroupIdentifier"

    /// Dedicated subdirectory inside the App Group container for Now Playing widget snapshots and artwork.
    public static let sharedDirectoryName = "ToccataSystemMedia"

    /// Reads and validates the configured App Group identifier from a bundle's `Info.plist`.
    public static func appGroupIdentifier(in bundle: Bundle = .main) -> String? {
        appGroupIdentifier(from: bundle.infoDictionary)
    }

    /// Reads and validates the configured App Group identifier from an `Info.plist` dictionary.
    public static func appGroupIdentifier(from infoDictionary: [String: Any]?) -> String? {
        guard let raw = infoDictionary?[appGroupInfoPlistKey] as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("$("),
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("..") else {
            return nil
        }
        return trimmed
    }

    /// Resolves the shared storage directory inside the App Group container, or `nil` when
    /// `ToccataAppGroupIdentifier` is absent or unavailable in the current environment.
    public static func sharedDirectoryURL(
        bundle: Bundle = .main,
        containerURLProvider: (String) -> URL? = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        }
    ) -> URL? {
        sharedDirectoryURL(
            infoDictionary: bundle.infoDictionary,
            containerURLProvider: containerURLProvider
        )
    }

    /// Resolves the shared storage directory from an explicit `Info.plist` dictionary and container resolver.
    public static func sharedDirectoryURL(
        infoDictionary: [String: Any]?,
        containerURLProvider: (String) -> URL?
    ) -> URL? {
        guard let groupID = appGroupIdentifier(from: infoDictionary),
              let container = containerURLProvider(groupID) else {
            return nil
        }
        return container.appendingPathComponent(sharedDirectoryName, isDirectory: true)
    }
}
