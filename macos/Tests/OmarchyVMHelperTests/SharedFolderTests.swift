import Foundation
import Testing
@testable import OmarchyVMHelper

@Suite("Shared folder policy")
struct SharedFolderPolicyTests {
    private func temporaryHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("omarchy-share-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home.standardizedFileURL
    }

    @Test("an unavailable folder can be disabled and is shown as off")
    func disablesUnavailableFolder() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let available = home.appendingPathComponent("Projects").path
        let missing = home.appendingPathComponent("Work").path
        try FileManager.default.createDirectory(atPath: available, withIntermediateDirectories: true)
        var preference = SharedFolderPreference(folders: [SharedFolder(path: missing, isEnabled: false), SharedFolder(path: available, isEnabled: true)], isEnabled: true)
        let data = try JSONEncoder().encode(preference)
        let saved = try SharedFolderPolicy.selection(String(decoding: data, as: UTF8.self), homeDirectory: home.path)
        #expect(saved == preference)
        let state = SharedFolderMenuState.make(preference: saved, homeDirectory: home.path)
        let summary = StartMenuPresentation.sharedFolder(state: state)
        #expect(summary.isGranted)
        #expect((summary.compactDetailLines ?? []).prefix(2).last == "In Omarchy: Off")
        #expect((summary.compactDetailLines ?? []).joined().contains("Projects"))
        preference.folders = preference.folders.map { SharedFolder(path: $0.path, isEnabled: false) }
        let allDisabled = try SharedFolderPolicy.selection(String(decoding: JSONEncoder().encode(preference), as: UTF8.self), homeDirectory: home.path)
        let off = StartMenuPresentation.sharedFolder(state: SharedFolderMenuState.make(preference: allDisabled, homeDirectory: home.path))
        #expect(!off.isGranted)
        #expect(off.detail.contains("Off"))
        preference.folders = preference.folders.map { SharedFolder(path: $0.path) }
        #expect(throws: SharedFolderPolicyError.missing(missing)) {
            try SharedFolderPolicy.selection(
                String(decoding: JSONEncoder().encode(preference), as: UTF8.self),
                homeDirectory: home.path,
                previouslySavedFolders: [missing: false, available: false]
            )
        }
    }

    @Test("unavailable folders do not prevent available folders from being exported")
    func skipsUnavailableFoldersAtLaunch() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let first = home.appendingPathComponent("Missing").path
        let second = home.appendingPathComponent("Projects").path
        try FileManager.default.createDirectory(atPath: second, withIntermediateDirectories: true)
        let preference = SharedFolderPreference(folders: [SharedFolder(path: first), SharedFolder(path: second)], isEnabled: true)
        let launch = SharedFolderLaunchConfiguration.make(baseEnvironment: [:], preference: preference, homeDirectory: home.path)
        #expect(launch.sharedFolders == [second])
        #expect(launch.environment[SharedFolderPolicy.environmentKey] == second)
    }

    @Test("disconnected folders do not block disabling or removing another folder")
    func editsDisconnectedFolders() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        var preference = SharedFolderPreference(folders: [
            SharedFolder(path: home.path + "/Work"),
            SharedFolder(path: home.path + "/Projects"),
        ], isEnabled: true)
        for path in preference.folders.map(\.path) {
            let data = try JSONEncoder().encode(preference)
            preference = try SharedFolderPolicy.selection(
                String(decoding: data, as: UTF8.self),
                homeDirectory: home.path,
                previouslySavedFolders: Dictionary(uniqueKeysWithValues: preference.folders.map { ($0.path, $0.isEnabled) })
            )
            #expect(preference.folders.map(\.path).contains(path))
            if let index = preference.folders.firstIndex(where: { $0.path == path }) {
                preference.folders[index].isEnabled = false
            }
        }
        var allDisabled = preference
        allDisabled.isEnabled = false
        let disabled = try SharedFolderPolicy.selection(
            String(decoding: JSONEncoder().encode(allDisabled), as: UTF8.self),
            homeDirectory: home.path,
            previouslySavedFolders: Dictionary(uniqueKeysWithValues: preference.folders.map { ($0.path, $0.isEnabled) })
        )
        #expect(disabled.folders.count == 2)
        #expect(!disabled.isEnabled)
        var removed = disabled
        removed.folders.removeAll { $0.path.hasSuffix("/Work") }
        let saved = try SharedFolderPolicy.selection(
            String(decoding: JSONEncoder().encode(removed), as: UTF8.self),
            homeDirectory: home.path,
            previouslySavedFolders: Dictionary(uniqueKeysWithValues: disabled.folders.map { ($0.path, $0.isEnabled) })
        )
        #expect(saved.folders.map(\.path) == [home.path + "/Projects"])
    }

    @Test("JSON picker selections reject the home folder and Library")
    func rejectsUnsafeJSONPickerSelections() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let library = home.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)

        for path in [home.path, library.path] {
            let preference = SharedFolderPreference(folders: [SharedFolder(path: path)], isEnabled: true)
            let encoded = String(decoding: try JSONEncoder().encode(preference), as: UTF8.self)
            #expect(throws: (any Error).self) {
                try SharedFolderPolicy.selection(encoded, homeDirectory: home.path)
            }
        }
    }

    @Test("shared-folder selection is capped at the supported maximum")
    func capsSharedFolderSelection() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = (1...(SharedFolderPolicy.maximumFolderCount + 1)).map { "Folder\($0)" }
        for name in paths {
            try FileManager.default.createDirectory(
                at: home.appendingPathComponent(name, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        let eight = paths.prefix(SharedFolderPolicy.maximumFolderCount).map {
            home.appendingPathComponent($0).path
        }
        let accepted = try SharedFolderPolicy.selection(eight.joined(separator: "\n"), homeDirectory: home.path)
        #expect(accepted.folders.count == SharedFolderPolicy.maximumFolderCount)

        let nine = SharedFolderPreference(
            folders: paths.map { SharedFolder(path: home.appendingPathComponent($0).path) },
            isEnabled: true
        )
        let encoded = String(decoding: try JSONEncoder().encode(nine), as: UTF8.self)
        #expect(throws: SharedFolderPolicyError.tooManyFolders(SharedFolderPolicy.maximumFolderCount)) {
            try SharedFolderPolicy.selection(encoded, homeDirectory: home.path)
        }
    }

    @Test("JSON edits preserve unavailable previously saved paths")
    func preservesUnavailableSavedPathsDuringEdits() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let unavailable = home.path + "/Disconnected"
        let preference = SharedFolderPreference(
            folders: [SharedFolder(path: unavailable, isEnabled: false)],
            isEnabled: true
        )
        let encoded = String(decoding: try JSONEncoder().encode(preference), as: UTF8.self)
        let edited = try SharedFolderPolicy.selection(
            encoded,
            homeDirectory: home.path,
            previouslySavedFolders: [unavailable: false]
        )
        #expect(edited == preference)
    }

    @Test("multiple folders are exported and disabled folders are omitted")
    func multipleFolders() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = ["Work", "Projects"].map { home.appendingPathComponent($0).path }
        for path in paths {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        var preference = try SharedFolderPolicy.selection(paths.joined(separator: "\n"), homeDirectory: home.path)
        let all = SharedFolderLaunchConfiguration.make(baseEnvironment: [:], preference: preference, homeDirectory: home.path)
        #expect(all.environment[SharedFolderPolicy.environmentKey] == paths.joined(separator: "\n"))
        preference.folders[0].isEnabled = false
        let selected = SharedFolderLaunchConfiguration.make(baseEnvironment: [:], preference: preference, homeDirectory: home.path)
        #expect(selected.environment[SharedFolderPolicy.environmentKey] == paths[1])
        #expect(throws: SharedFolderPolicyError.duplicate) {
            try SharedFolderPolicy.selection(paths[0] + "\n" + paths[0], homeDirectory: home.path)
        }
    }

    @Test("accepts an owned folder inside the home directory and canonicalizes it")
    func acceptsOwnedFolder() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let shared = home.appendingPathComponent("Public", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let messy = home.path + "/./Public/"

        let canonical = try SharedFolderPolicy.validate(messy, homeDirectory: home.path)
        #expect(canonical == shared.resolvingSymlinksInPath().path)
    }

    @Test("rejects the home folder, Library, system roots, symlinks, and missing paths")
    func rejectsUnsafeFolders() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let library = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let real = home.appendingPathComponent("Real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = home.appendingPathComponent("Link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        #expect(throws: SharedFolderPolicyError.homeDirectory) {
            try SharedFolderPolicy.validate(home.path, homeDirectory: home.path)
        }
        #expect(throws: SharedFolderPolicyError.libraryDirectory) {
            try SharedFolderPolicy.validate(library.path, homeDirectory: home.path)
        }
        #expect(throws: SharedFolderPolicyError.systemDirectory("/")) {
            try SharedFolderPolicy.validate("/", homeDirectory: home.path)
        }
        #expect(throws: SharedFolderPolicyError.notAbsolute) {
            try SharedFolderPolicy.validate("relative/folder", homeDirectory: home.path)
        }
        #expect(throws: SharedFolderPolicyError.unsupportedCharacter) {
            try SharedFolderPolicy.validate(real.path + ",id=evil", homeDirectory: home.path)
        }
        #expect(throws: SharedFolderPolicyError.symbolicLink(link.path)) {
            try SharedFolderPolicy.validate(link.path, homeDirectory: home.path)
        }
        #expect(throws: SharedFolderPolicyError.missing(home.path + "/Nope")) {
            try SharedFolderPolicy.validate(home.path + "/Nope", homeDirectory: home.path)
        }
    }

    @Test("launch environment publishes only a valid enabled folder and strips inherited values")
    func launchEnvironment() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let shared = home.appendingPathComponent("Shared", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let base = [
            "KEEP_ME": "yes",
            SharedFolderPolicy.environmentKey: "/leaked",
        ]

        let enabled = SharedFolderLaunchConfiguration.make(
            baseEnvironment: base,
            preference: SharedFolderPreference(folders: [SharedFolder(path: shared.path)], isEnabled: true),
            homeDirectory: home.path
        )
        #expect(enabled.sharedFolders == [shared.resolvingSymlinksInPath().path])
        #expect(enabled.environment[SharedFolderPolicy.environmentKey] == shared.resolvingSymlinksInPath().path)
        #expect(enabled.environment["KEEP_ME"] == "yes")

        let disabled = SharedFolderLaunchConfiguration.make(
            baseEnvironment: base,
            preference: SharedFolderPreference(folders: [SharedFolder(path: shared.path)], isEnabled: false),
            homeDirectory: home.path
        )
        #expect(disabled.sharedFolders.isEmpty)
        #expect(disabled.environment == ["KEEP_ME": "yes"])

        let invalid = SharedFolderLaunchConfiguration.make(
            baseEnvironment: base,
            preference: SharedFolderPreference(folders: [SharedFolder(path: home.path)], isEnabled: true),
            homeDirectory: home.path
        )
        #expect(invalid.sharedFolders.isEmpty)
        #expect(invalid.environment[SharedFolderPolicy.environmentKey] == nil)
    }

    @Test("unavailable folders report problems on their own rows")
    func perFolderProblems() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let good = home.appendingPathComponent("Work").path
        try FileManager.default.createDirectory(atPath: good, withIntermediateDirectories: true)
        let state = SharedFolderMenuState.make(preference: SharedFolderPreference(folders: [
            SharedFolder(path: good),
            SharedFolder(path: home.path + "/Missing"),
            SharedFolder(path: home.path + "/Disconnected"),
            SharedFolder(path: home.path + "/Disabled", isEnabled: false),
        ], isEnabled: true), homeDirectory: home.path)
        #expect(state.folders[0].problem == nil)
        #expect(state.folders[1].problem?.contains("Missing") == true)
        #expect(state.folders[2].problem?.contains("Disconnected") == true)
        #expect(state.folders[3].problem == nil)
        #expect(state.problem == state.folders[1].problem)
    }

    @Test("menu state reports a remembered folder, its switch, and a stale-path problem")
    func menuState() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let shared = home.appendingPathComponent("Docs", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)

        let on = SharedFolderMenuState.make(
            preference: SharedFolderPreference(folders: [SharedFolder(path: shared.path)], isEnabled: true),
            homeDirectory: home.path
        )
        #expect(on == SharedFolderMenuState(folders: [SharedFolderMenuEntry(path: shared.path, displayPath: "~/Docs", isEnabled: true)], isEnabled: true, problem: nil))

        let stale = SharedFolderMenuState.make(
            preference: SharedFolderPreference(folders: [SharedFolder(path: home.path + "/Gone")], isEnabled: true),
            homeDirectory: home.path
        )
        #expect(stale.isEnabled)
        #expect(stale.problem != nil)

        #expect(SharedFolderMenuState.make(preference: .disabled, homeDirectory: home.path) == .disabled)
    }
}

@Suite("Shared folder guest link name")
struct SharedFolderGuestLinkNameTests {
    @Test("the guest link takes the Mac folder's own name")
    func usesBasename() {
        #expect(SharedFolderPolicy.guestLinkName("/Users/someone/Work") == "Work")
        #expect(SharedFolderPolicy.guestLinkName("/Users/someone/Wörk Files/") == "Wörk Files")
        #expect(SharedFolderPolicy.guestLinkName("/") == "Mac")
    }
}

@Suite("Shared folder preferences")
struct SharedFolderPreferenceStoreTests {
    @Test("upstream single-folder settings migrate with their enabled state")
    func migratesLegacySelection() {
        let fixture = DefaultsFixture()
        defer { fixture.cleanUp() }
        for enabled in [true, false] {
            let json = "{\"schemaVersion\":1,\"path\":\"/Users/me/Work\",\"isEnabled\":\(enabled)}"
            fixture.defaults.set(Data(json.utf8), forKey: SharedFolderPreferenceStore.key)
            let migrated = SharedFolderPreference(folders: [SharedFolder(path: "/Users/me/Work")], isEnabled: enabled)
            #expect(fixture.store.load() == migrated)
            fixture.store.save(migrated)
            #expect(fixture.store.load() == migrated)
        }
    }

    @Test("a chosen folder and its switch survive a relaunch")
    func persistsSelection() {
        let fixture = DefaultsFixture()
        defer { fixture.cleanUp() }

        #expect(fixture.store.load() == .disabled)
        fixture.store.save(SharedFolderPreference(folders: [SharedFolder(path: "/Users/me/Public")], isEnabled: true))
        #expect(SharedFolderPreferenceStore(defaults: fixture.defaults).load()
            == SharedFolderPreference(folders: [SharedFolder(path: "/Users/me/Public")], isEnabled: true))
        fixture.store.save(SharedFolderPreference(folders: [SharedFolder(path: "/Users/me/Public")], isEnabled: false))
        #expect(fixture.store.load() == SharedFolderPreference(folders: [SharedFolder(path: "/Users/me/Public")], isEnabled: false))
        #expect(fixture.store.load().activePaths.isEmpty)
    }

    @Test("corrupt, relative, or future-schema values fall back to disabled")
    func rejectsCorruptValues() {
        let fixture = DefaultsFixture()
        defer { fixture.cleanUp() }

        fixture.defaults.set(Data("junk".utf8), forKey: SharedFolderPreferenceStore.key)
        #expect(fixture.store.load() == .disabled)
        fixture.defaults.set(
            Data(#"{"schemaVersion":99,"path":"/x","isEnabled":true}"#.utf8),
            forKey: SharedFolderPreferenceStore.key
        )
        #expect(fixture.store.load() == .disabled)
        fixture.defaults.set(
            Data(#"{"schemaVersion":1,"path":"relative","isEnabled":true}"#.utf8),
            forKey: SharedFolderPreferenceStore.key
        )
        #expect(fixture.store.load() == .disabled)
        fixture.defaults.set(
            Data(#"{"schemaVersion":1,"path":null,"isEnabled":true}"#.utf8),
            forKey: SharedFolderPreferenceStore.key
        )
        #expect(fixture.store.load() == .disabled)
    }

    private final class DefaultsFixture {
        let suiteName = "dev.tryomarchy.native.tests.\(UUID().uuidString)"
        let defaults: UserDefaults
        let store: SharedFolderPreferenceStore

        init() {
            defaults = UserDefaults(suiteName: suiteName)!
            defaults.removePersistentDomain(forName: suiteName)
            store = SharedFolderPreferenceStore(defaults: defaults)
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: suiteName)
        }
    }
}
