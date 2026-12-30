import SwiftUI

/// What changed in the last release with news, shown once when the launcher
/// opens after an update. A fixes-only release leaves this unchanged, so it
/// shows nothing. An item that is a setting carries its switch, so people can
/// try it from there. See docs/releasing.md.
enum WhatsNew {
    enum Setting {}

    struct Item: Identifiable {
        let id: String
        let symbol: String
        let color: Color
        let title: String
        var badge: String?
        let detail: String
        var setting: Setting?
    }

    static let version = AppReleaseVersion("1.7.0")!
    static let releaseNotesURL = AppRelease.releasesURL.appendingPathComponent("tag/v1.7.0")

    static let items: [Item] = [
        Item(
            id: "virtiofs-shared-folder",
            symbol: "folder.fill",
            color: .blue,
            title: "Faster Shared Folder",
            detail: "Your Mac shared folder now uses virtio-fs, speeding up file operations and Git while adding writable memory-mapped files and SQLite support."
        ),
        Item(
            id: "faster-vm-performance",
            symbol: "bolt.fill",
            color: .orange,
            title: "Faster Graphics, Networking, and Disk",
            detail: "Async GPU fences, faster texture uploads, offloaded NAT TCP networking, and tuned disk writes speed up everyday work while cutting idle Mac CPU."
        ),
        Item(
            id: "bitwarden-touch-id",
            symbol: "touchid",
            color: .indigo,
            title: "Touch ID for Bitwarden",
            detail: "Unlock Bitwarden with your Mac’s Touch ID. Turn it on in Omarchy under Setup → Security → Touch ID for Bitwarden, then enable File → Settings → Security → Unlock with system authentication in Bitwarden."
        ),
        Item(
            id: "fixes",
            symbol: "wrench.and.screwdriver.fill",
            color: .gray,
            title: "Fixes",
            detail: "Shift + mouse wheel horizontal scrolling works again, held arrow keys keep repeating with Korean enabled, clicks in the immersive camera strip land on the first try, and more. For more information, check the release notes."
        ),
    ]

    static var hasSettings: Bool {
        items.contains { $0.setting != nil }
    }

    /// Once per version, to people who already have a VM: a new install
    /// starts with Get Started instead.
    static func isDue(seen: AppReleaseVersion?, hasExistingVM: Bool) -> Bool {
        guard hasExistingVM else { return false }
        return seen.map { version > $0 } ?? true
    }

    /// A new install has nothing to catch up on. A VM on a drive that is not
    /// connected is not a new install, so it still sees this once it is back.
    static func skipsForNewInstall(hasExistingVM: Bool, storageIsReachable: Bool) -> Bool {
        !hasExistingVM && storageIsReachable
    }

    /// A drive that was not unmounted cleanly can leave its folder behind in
    /// /Volumes, so this asks whether that folder is a volume.
    static func driveIsConnected(
        for path: String,
        isVolume: (URL) -> Bool = isMountedVolume
    ) -> Bool {
        let components = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        guard components.count > 2, components[1] == "Volumes" else { return true }
        return isVolume(URL(fileURLWithPath: "/Volumes/\(components[2])"))
    }

    static func isMountedVolume(_ url: URL) -> Bool {
        (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isVolumeKey]).isVolume) == true
    }
}

/// The last version whose What's New the launcher showed or skipped.
struct WhatsNewPreferences {
    private let defaults: UserDefaults
    private static let seenVersionKey = "LauncherWhatsNewSeenVersion"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var seenVersion: AppReleaseVersion? {
        get { defaults.string(forKey: Self.seenVersionKey).flatMap(AppReleaseVersion.init) }
        nonmutating set { defaults.set(newValue?.description, forKey: Self.seenVersionKey) }
    }
}
