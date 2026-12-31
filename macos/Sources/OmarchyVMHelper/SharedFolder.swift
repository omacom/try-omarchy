import Darwin
import Foundation

/// One Mac folder that the guest may read and write under its own name.
struct SharedFolder: Equatable, Codable {
    var path: String
    var isEnabled: Bool = true
}

struct SharedFolderPreference: Equatable, Codable {
    var folders: [SharedFolder] = []
    var isEnabled: Bool = false

    static let disabled = Self()

    /// The folders the launcher exports, or an empty list when sharing is off.
    var activePaths: [String] {
        isEnabled ? folders.filter(\.isEnabled).map(\.path) : []
    }
}

struct SharedFolderPreferenceStore {
    static let key = "sharedFolderPreferences"
    static let schemaVersion = 2

    private let storage: any LauncherSettingsStorage

    init(storage: any LauncherSettingsStorage) {
        self.storage = storage
    }

    init(defaults: UserDefaults) {
        self.init(storage: defaults)
    }

    func load() -> SharedFolderPreference {
        guard let data = storage.settingData(forKey: Self.key) else { return .disabled }
        let decoder = JSONDecoder()
        let preference: SharedFolderPreference
        if let payload = try? decoder.decode(Payload.self, from: data), payload.schemaVersion == Self.schemaVersion {
            preference = payload.preference
        } else if let legacy = try? decoder.decode(LegacyPayload.self, from: data), legacy.schemaVersion == 1 {
            preference = SharedFolderPreference(
                folders: legacy.path.map { [SharedFolder(path: $0)] } ?? [],
                isEnabled: legacy.isEnabled && legacy.path != nil
            )
        } else {
            return .disabled
        }
        guard preference.folders.allSatisfy({ !$0.path.isEmpty && $0.path.hasPrefix("/") }) else { return .disabled }
        return preference
    }

    func save(_ preference: SharedFolderPreference) {
        let payload = Payload(schemaVersion: Self.schemaVersion, preference: preference)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? storage.setSettingData(data, forKey: Self.key)
    }

    private struct Payload: Codable {
        let schemaVersion: Int
        let preference: SharedFolderPreference
    }

    private struct LegacyPayload: Decodable {
        let schemaVersion: Int
        let path: String?
        let isEnabled: Bool
    }
}

enum SharedFolderPolicyError: LocalizedError, Equatable {
    case duplicate
    case tooManyFolders(Int)
    case notAbsolute
    case unsupportedCharacter
    case missing(String)
    case symbolicLink(String)
    case notOwned(String)
    case systemDirectory(String)
    case homeDirectory
    case libraryDirectory

    var errorDescription: String? {
        switch self {
        case .duplicate: "Choose folders with distinct paths and names."
        case .tooManyFolders(let maximum): "Share up to \(maximum) folders at a time."
        case .notAbsolute: "The shared folder must be an absolute path."
        case .unsupportedCharacter: "The shared folder path contains a character QEMU cannot pass through."
        case .missing(let path): "The shared folder no longer exists: \(path)"
        case .symbolicLink(let path): "The shared folder cannot be a symbolic link: \(path)"
        case .notOwned(let path): "The shared folder must belong to you: \(path)"
        case .systemDirectory(let path): "System folders cannot be shared: \(path)"
        case .homeDirectory: "Choose a folder inside your home folder rather than the whole home folder."
        case .libraryDirectory: "The Library folder cannot be shared."
        }
    }
}

/// Mirrors the launcher script's own checks so the start menu can explain a
/// rejected folder before QEMU ever sees it. The guest gains full read/write
/// access as the Mac user, so whole-home and system trees stay off limits.
enum SharedFolderPolicy {
    static let environmentKey = "OMARCHY_QEMU_GPU_SHARED_FOLDER"
    static let maximumFolderCount = 8
    static let systemDirectories: Set<String> = [
        "/", "/Users", "/private", "/private/tmp", "/tmp", "/System", "/Library", "/Applications", "/Volumes",
    ]

    /// Returns the canonical, symlink-resolved path for a valid folder.
    static func validate(
        _ path: String,
        homeDirectory: String,
        fileManager: FileManager = .default
    ) throws -> String {
        guard path.hasPrefix("/") else { throw SharedFolderPolicyError.notAbsolute }
        guard !path.contains("\n"), !path.contains("\r"), !path.contains(","), !path.utf8.contains(0) else {
            throw SharedFolderPolicyError.unsupportedCharacter
        }
        let standardized = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        var information = stat()
        guard Darwin.lstat(standardized.path, &information) == 0 else {
            throw SharedFolderPolicyError.missing(standardized.path)
        }
        guard (information.st_mode & S_IFMT) != S_IFLNK else {
            throw SharedFolderPolicyError.symbolicLink(standardized.path)
        }
        guard (information.st_mode & S_IFMT) == S_IFDIR else {
            throw SharedFolderPolicyError.missing(standardized.path)
        }
        let canonical = standardized.resolvingSymlinksInPath().path
        guard !canonical.contains(",") else { throw SharedFolderPolicyError.unsupportedCharacter }
        guard !systemDirectories.contains(canonical) else {
            throw SharedFolderPolicyError.systemDirectory(canonical)
        }
        guard information.st_uid == getuid() else {
            throw SharedFolderPolicyError.notOwned(canonical)
        }
        let home = URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
        guard canonical != home else { throw SharedFolderPolicyError.homeDirectory }
        let library = home + "/Library"
        guard canonical != library, !canonical.hasPrefix(library + "/") else {
            throw SharedFolderPolicyError.libraryDirectory
        }
        return canonical
    }

    /// The name the guest links inside its home directory.
    static func guestLinkName(_ path: String) -> String {
        let name = URL(fileURLWithPath: path, isDirectory: true).lastPathComponent
        return name.isEmpty || name == "/" ? "Mac" : name
    }

    static func selection(
        _ value: String,
        homeDirectory: String,
        previouslySavedFolders: [String: Bool] = [:]
    ) throws -> SharedFolderPreference {
        if value.hasPrefix("{") {
            let preference = try JSONDecoder().decode(SharedFolderPreference.self, from: Data(value.utf8))
            let paths = preference.folders.map(\.path)
            guard paths.allSatisfy({ !$0.isEmpty && $0.hasPrefix("/") }),
                  Set(paths).count == paths.count,
                  Set(paths.map(guestLinkName)).count == paths.count else {
                throw SharedFolderPolicyError.duplicate
            }
            let enabledCount = preference.folders.filter(\.isEnabled).count
            let previouslyEnabledCount = previouslySavedFolders.values.filter { $0 }.count
            guard enabledCount <= Self.maximumFolderCount || enabledCount <= previouslyEnabledCount else {
                throw SharedFolderPolicyError.tooManyFolders(Self.maximumFolderCount)
            }
            // Saved paths may have become unavailable since the last launch.
            // Keep allowing edits to those rows, but validate every new or
            // re-enabled path before persisting it as an enabled share.
            for folder in preference.folders where folder.isEnabled && previouslySavedFolders[folder.path] != true {
                _ = try validate(folder.path, homeDirectory: homeDirectory)
            }
            return preference
        }
        let paths = try value.components(separatedBy: "\n").map {
            try validate($0, homeDirectory: homeDirectory)
        }
        guard Set(paths).count == paths.count,
              Set(paths.map(guestLinkName)).count == paths.count else {
            throw SharedFolderPolicyError.duplicate
        }
        guard paths.count <= Self.maximumFolderCount else {
            throw SharedFolderPolicyError.tooManyFolders(Self.maximumFolderCount)
        }
        return SharedFolderPreference(folders: paths.map { SharedFolder(path: $0) }, isEnabled: true)
    }

    static func displayPath(_ path: String, homeDirectory: String) -> String {
        if path == homeDirectory {
            return "~"
        }
        if path.hasPrefix(homeDirectory + "/") {
            return "~" + path.dropFirst(homeDirectory.count)
        }
        return path
    }
}

struct SharedFolderLaunchConfiguration: Equatable {
    let sharedFolders: [String]
    let environment: [String: String]

    /// Publishes the validated folders to the launcher script, or removes any
    /// inherited value so an environment leak can never share a folder the
    /// user did not pick in this app.
    static func make(
        baseEnvironment: [String: String],
        preference: SharedFolderPreference,
        homeDirectory: String,
        fileManager: FileManager = .default
    ) -> Self {
        var environment = baseEnvironment
        environment.removeValue(forKey: SharedFolderPolicy.environmentKey)
        var paths: [String] = []
        for path in preference.activePaths {
            do {
                let canonical = try SharedFolderPolicy.validate(path, homeDirectory: homeDirectory, fileManager: fileManager)
                guard !paths.contains(canonical), !paths.contains(where: { SharedFolderPolicy.guestLinkName($0) == SharedFolderPolicy.guestLinkName(canonical) }) else {
                    fputs("[shared-folder] \(path) duplicates another selected folder and will not be shared\n", stderr)
                    continue
                }
                paths.append(canonical)
            } catch {
                fputs("[shared-folder] \(error.localizedDescription); this folder will not be shared for this launch\n", stderr)
            }
        }
        if !paths.isEmpty {
            environment[SharedFolderPolicy.environmentKey] = paths.joined(separator: "\n")
        }
        return Self(sharedFolders: paths, environment: environment)
    }
}

/// What the start menu shows for each selected folder.
struct SharedFolderMenuEntry: Equatable {
    let path: String
    let displayPath: String
    let isEnabled: Bool
    var problem: String? = nil
}

struct SharedFolderMenuState: Equatable {
    let folders: [SharedFolderMenuEntry]
    let isEnabled: Bool
    let problem: String?

    static let disabled = Self(folders: [], isEnabled: false, problem: nil)

    var preference: SharedFolderPreference {
        SharedFolderPreference(folders: folders.map { SharedFolder(path: $0.path, isEnabled: $0.isEnabled) }, isEnabled: isEnabled)
    }

    static func make(
        preference: SharedFolderPreference,
        homeDirectory: String,
        fileManager: FileManager = .default
    ) -> Self {
        let folders = preference.folders.map { folder in
            var problem: String?
            if preference.isEnabled && folder.isEnabled {
                do {
                    _ = try SharedFolderPolicy.validate(folder.path, homeDirectory: homeDirectory, fileManager: fileManager)
                } catch {
                    problem = error.localizedDescription
                }
            }
            return SharedFolderMenuEntry(
                path: folder.path,
                displayPath: SharedFolderPolicy.displayPath(folder.path, homeDirectory: homeDirectory),
                isEnabled: folder.isEnabled,
                problem: problem
            )
        }
        return Self(folders: folders, isEnabled: preference.isEnabled, problem: folders.compactMap(\.problem).first)
    }
}
