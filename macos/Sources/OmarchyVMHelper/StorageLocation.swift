import Darwin
import Foundation

/// Where the persistent VM workspace lives.
///
/// `containerPath` is the folder the user picked, used directly as the
/// workspace root — Omarchy never creates a folder inside it on the user's
/// behalf. A folder must already be empty, or already be a workspace Omarchy
/// has used before, to be accepted; anything else is rejected with an
/// explanation rather than silently restructured. `nil` means the default
/// location under Application Support.
struct StorageLocationPreference: Equatable {
    var containerPath: String?

    static let `default` = Self(containerPath: nil)

    var isDefault: Bool { containerPath == nil }
}

struct StorageLocationPreferenceStore {
    static let key = "storageLocationPreferences"
    static let schemaVersion = 1

    private let storage: any LauncherSettingsStorage

    init(storage: any LauncherSettingsStorage) {
        self.storage = storage
    }

    init(defaults: UserDefaults) {
        self.init(storage: defaults)
    }

    func load() -> StorageLocationPreference {
        guard let data = storage.settingData(forKey: Self.key),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.schemaVersion == Self.schemaVersion else {
            return .default
        }
        if let path = payload.containerPath, path.isEmpty || !path.hasPrefix("/") {
            return .default
        }
        return StorageLocationPreference(containerPath: payload.containerPath)
    }

    /// Set when a choice is stored but unusable. The default folder is then
    /// a different VM, never a safe answer.
    func problem() -> String? {
        if let reason = storage.untrustedReason { return "Omarchy’s VM folder setting can’t be read: \(reason)" }
        guard let data = storage.settingData(forKey: Self.key) else { return nil }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.schemaVersion == Self.schemaVersion,
              payload.containerPath.map({ $0.hasPrefix("/") }) ?? true
        else { return "Omarchy’s VM folder setting was saved by a newer version or is damaged." }
        return nil
    }

    func save(_ preference: StorageLocationPreference) throws {
        let payload = Payload(
            schemaVersion: Self.schemaVersion,
            containerPath: preference.containerPath
        )
        try storage.setSettingData(JSONEncoder().encode(payload), forKey: Self.key)
    }

    private struct Payload: Codable {
        let schemaVersion: Int
        let containerPath: String?
    }
}

/// The factory identity and disk sizes from `Resources/guest/factory.json`.
/// The app needs them to say how much room a chosen volume must have before
/// the launcher tries to use it.
struct BundledGuestMetrics: Equatable {
    var identity: String
    var sourceDiskBytes: Int64
    var workingDiskBytes: Int64
    /// The compressed image a release app downloads before its first VM; it
    /// sits beside the decompressed factory until the VM has started.
    var downloadBytes: Int64 = 0
}

/// How much room the workspace needs on the chosen volume.
///
/// A new disk is decompressed directly into the workspace, then expanded
/// sparsely. Its initial bytes and boot headroom must fit; the selected virtual
/// capacity is a longer-term space target rather than an immediate allocation.
struct StorageSpaceRequirement: Equatable {
    var sourceBytes: Int64
    var workingBytes: Int64
    var downloadBytes: Int64 = 0

    static let headroomBytes: Int64 = 1_073_741_824

    /// Below this the workspace cannot even be created.
    var floorBytes: Int64 {
        sourceBytes + downloadBytes + Self.headroomBytes
    }

    /// Below this the VM starts but the guest can run out of room later.
    var comfortBytes: Int64 {
        workingBytes + Self.headroomBytes
    }
}

enum StorageLocationPolicyError: LocalizedError, Equatable {
    case notAbsolute
    case unsupportedCharacter
    case missing(String)
    case symbolicLink(String)
    case notDirectory(String)
    case notOwned(String)
    case unsafeRoot(String)
    case isVolumeRoot(String)
    case notEmpty(String)
    case invalidWorkspaceMarker(String)
    case volumeUnreadable(String)
    case notLocalVolume(String)
    case unsupportedFilesystem(filesystem: String, volume: String)
    case insufficientSpace(volume: String, needed: Int64, available: Int64)

    var errorDescription: String? {
        switch self {
        case .notAbsolute:
            "The Omarchy data folder must be an absolute path."
        case .unsupportedCharacter:
            "That folder path contains a character the launcher cannot pass through."
        case .missing(let path):
            "That folder no longer exists: \(path)"
        case .symbolicLink(let path):
            "The Omarchy data folder cannot be a symbolic link: \(path)"
        case .notDirectory(let path):
            "Choose a folder rather than a file: \(path)"
        case .notOwned(let path):
            "The Omarchy data folder must belong to you: \(path)"
        case .unsafeRoot(let path):
            "That location is too broad to hold the Omarchy VM: \(path)"
        case .isVolumeRoot(let path):
            "Choose a folder inside \(path), not the drive itself. For example, create a folder named \"\(StorageLocationPolicy.workspaceDirectoryName)\" there and pick that."
        case .notEmpty(let path):
            "This folder already has files in it: \(path). Omarchy only uses an empty folder, so it never mixes its virtual machine with anything else stored there. Choose or create an empty folder instead."
        case .invalidWorkspaceMarker(let path):
            "This folder looks like an Omarchy workspace, but its \"\(StorageLocationPolicy.rootMarkerName)\" file is damaged, so the VM here cannot be opened safely: \(path). Delete that file to reuse the folder as an empty one, or choose a different folder."
        case .volumeUnreadable(let path):
            "Try Omarchy could not read the disk that holds \(path)."
        case .notLocalVolume(let volume):
            "\(volume) is a network volume. Omarchy needs a local APFS disk so it can lock the VM safely."
        case .unsupportedFilesystem(let filesystem, let volume):
            "\(volume) is formatted as \(filesystem.uppercased()). Omarchy needs an APFS disk: the VM disk grows as you use it, and other formats would claim its full size right away."
        case .insufficientSpace(let volume, let needed, let available):
            "\(volume) has \(StorageLocationPolicy.format(bytes: available)) free. Omarchy needs at least \(StorageLocationPolicy.format(bytes: needed)) to create the VM."
        }
    }
}

/// A validated choice: the folder the user picked, the workspace inside it, and
/// anything worth telling them before they commit.
struct StorageLocationResolution: Equatable {
    var containerPath: String
    var stateRoot: String
    var capabilities: VolumeCapabilities
    /// Set when the volume clears the floor but not the comfort target.
    var spaceWarning: String?
}

/// Mirrors the launcher's own state-root checks so the start menu can explain a
/// rejected folder before QEMU ever sees it, and adds the two guards the shell
/// library cannot express cheaply: the filesystem must be APFS, and a new VM
/// must have room for the factory image. An existing VM is launched from its
/// recorded disk without materializing the current app's factory image.
enum StorageLocationPolicy {
    static let environmentKey = "OMARCHY_QEMU_GPU_STATE_ROOT"
    static let workspaceDirectoryName = "Try Omarchy"
    static let rootMarkerName = ".omarchy-qemu-storage"

    /// The marker's only valid contents. Kept byte-identical to the marker
    /// run-qemu-gpu.sh writes. Change one and you must change both;
    /// StorageLocationContractTests pins them together.
    static let rootMarkerContent = "omarchy-qemu-storage-root-v1"

    /// Kept byte-identical to `validatedConfiguredRoot` in QEMUGPULauncher.swift
    /// and the storage-location check in run-qemu-gpu.sh. Change one and you
    /// must change all three.
    static let unsafeRoots: Set<String> = ["/", "/Users", "/private", "/private/tmp", "/tmp", "/Volumes"]

    /// Normalizes a chosen container path. The container itself is always the
    /// workspace root — `validate` below is what decides whether a container
    /// is acceptable, not this function.
    static func stateRoot(forContainer path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
    }

    /// Finder- or filesystem-owned entries that don't count as real content
    /// when deciding whether a picked folder is empty enough to use directly.
    private static let ignorableEntries: Set<String> = [".DS_Store", ".localized", "Icon\r", rootMarkerName]

    /// Whether the marker is one this app would itself have written.
    ///
    /// Mirrors the marker check in run-qemu-gpu.sh, which runs with umask 077,
    /// so the marker it writes is a private regular file. Checking only that *something*
    /// named `.omarchy-qemu-storage` exists would let the picker accept a folder
    /// the launcher then refuses, moving the failure from a message the user can
    /// act on to one the shell script prints mid-launch.
    static func hasValidRootMarker(in container: URL) -> Bool {
        let marker = container.appendingPathComponent(rootMarkerName, isDirectory: false)

        var information = stat()
        guard Darwin.lstat(marker.path, &information) == 0 else { return false }
        guard (information.st_mode & S_IFMT) == S_IFREG else { return false }
        guard information.st_uid == getuid() else { return false }
        // Only the nine permission bits matter, so a setuid marker still
        // reads as 600.
        guard (information.st_mode & 0o777) == 0o600 else { return false }

        guard let data = try? Data(contentsOf: marker),
              let contents = String(data: data, encoding: .utf8) else { return false }
        // Command substitution strips trailing newlines and nothing else, so a
        // marker that *starts* with one is content the shell would reject.
        // Trimming both ends here would accept it and defer the failure to
        // launch, which is the mismatch this check exists to prevent.
        var body = Substring(contents)
        while body.hasSuffix("\n") { body = body.dropLast() }
        return body == rootMarkerContent
    }

    /// Whether anything at all occupies the marker path, valid or not. A folder
    /// carrying a damaged marker must be rejected outright rather than falling
    /// through to the emptiness check, which ignores the marker name and would
    /// wave the folder through with a misleading explanation.
    private static func hasRootMarkerEntry(in container: URL) -> Bool {
        let marker = container.appendingPathComponent(rootMarkerName, isDirectory: false)
        var information = stat()
        return Darwin.lstat(marker.path, &information) == 0
    }

    static func canStageSettings(
        in folder: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        allowsMissingFolder: Bool = false
    ) -> Bool {
        let standardized = folder.standardizedFileURL
        var info = stat()
        if lstat(standardized.path, &info) != 0 {
            guard errno == ENOENT else { return false }
            if standardized == QEMUGPUStorageSpaceEstimate.storageRootURL(environment: [:]) {
                return true
            }
            let matchesExplicitOverride = environment[environmentKey]?.isEmpty == false
                && standardized == QEMUGPUStorageSpaceEstimate.storageRootURL(environment: environment)
            guard allowsMissingFolder || matchesExplicitOverride else { return false }
            return canCreateMissingRoot(standardized)
        }
        return info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid()
            && !hasRootMarkerEntry(in: standardized) && isEffectivelyEmpty(standardized, fileManager: .default)
    }

    private static func canCreateMissingRoot(_ folder: URL) -> Bool {
        guard !unsafeRoots.contains(folder.path) else { return false }
        var cursor = folder.deletingLastPathComponent().standardizedFileURL
        while true {
            var info = stat()
            if stat(cursor.path, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFDIR else { return false }
                let resolved = cursor.resolvingSymlinksInPath().path
                if resolved == "/Volumes" || resolved == "/" { return false }
                if resolved.hasPrefix("/Volumes/") {
                    var rootInfo = stat()
                    guard stat("/", &rootInfo) == 0, info.st_dev != rootInfo.st_dev else { return false }
                }
                return access(cursor.path, W_OK | X_OK) == 0
            }
            guard errno == ENOENT else { return false }
            let parent = cursor.deletingLastPathComponent().standardizedFileURL
            if parent.path == cursor.path { return false }
            cursor = parent
        }
    }

    private static func isEffectivelyEmpty(_ container: URL, fileManager: FileManager) -> Bool {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: container,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return false
        }
        return entries.allSatisfy { ignorableEntries.contains($0.lastPathComponent) }
    }

    static func validate(
        _ path: String,
        metrics: BundledGuestMetrics?,
        probe: VolumeProbing,
        volumeRootDetector: VolumeRootDetecting = FileManagerVolumeRootDetector(),
        fileManager: FileManager = .default
    ) throws -> StorageLocationResolution {
        guard path.hasPrefix("/") else { throw StorageLocationPolicyError.notAbsolute }
        guard !path.contains("\n"), !path.contains("\r"), !path.utf8.contains(0) else {
            throw StorageLocationPolicyError.unsupportedCharacter
        }

        let standardized = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        var information = stat()
        guard Darwin.lstat(standardized.path, &information) == 0 else {
            throw StorageLocationPolicyError.missing(standardized.path)
        }
        guard (information.st_mode & S_IFMT) != S_IFLNK else {
            throw StorageLocationPolicyError.symbolicLink(standardized.path)
        }
        guard (information.st_mode & S_IFMT) == S_IFDIR else {
            throw StorageLocationPolicyError.notDirectory(standardized.path)
        }

        // Breadth is checked before ownership, as SharedFolderPolicy does, so a
        // system directory reports what is actually wrong with it rather than
        // complaining that root owns it.
        let container = standardized.resolvingSymlinksInPath().path
        guard !unsafeRoots.contains(container) else {
            throw StorageLocationPolicyError.unsafeRoot(container)
        }
        guard information.st_uid == getuid() else {
            throw StorageLocationPolicyError.notOwned(container)
        }

        let containerURL = URL(fileURLWithPath: container, isDirectory: true)
        let isExistingWorkspace = hasValidRootMarker(in: containerURL)
        if !isExistingWorkspace, hasRootMarkerEntry(in: containerURL) {
            // The launcher would refuse this folder too, but only after the user
            // committed to it. Say so now, while they can still pick another.
            throw StorageLocationPolicyError.invalidWorkspaceMarker(container)
        }
        if !isExistingWorkspace {
            // Never restructure a folder the user picked: use it exactly as
            // given, or explain why not and let them pick again. A bare
            // volume root is refused even when empty — writing our files
            // directly onto a drive's top level is the one case nesting used
            // to exist to prevent.
            guard !volumeRootDetector.isVolumeRoot(containerURL) else {
                throw StorageLocationPolicyError.isVolumeRoot(container)
            }
            guard isEffectivelyEmpty(containerURL, fileManager: fileManager) else {
                throw StorageLocationPolicyError.notEmpty(container)
            }
        }
        let root = stateRoot(forContainer: container)

        let capabilities: VolumeCapabilities
        do {
            capabilities = try probe.capabilities(at: URL(fileURLWithPath: container, isDirectory: true))
        } catch {
            throw StorageLocationPolicyError.volumeUnreadable(container)
        }
        let volumeLabel = capabilities.volumeName ?? container
        guard capabilities.isLocal else {
            throw StorageLocationPolicyError.notLocalVolume(volumeLabel)
        }
        guard capabilities.supportsPersistentDisk else {
            throw StorageLocationPolicyError.unsupportedFilesystem(
                filesystem: capabilities.typeName,
                volume: volumeLabel
            )
        }

        var warning: String?
        let hasRecordedPersistentDisk = isExistingWorkspace
            && QEMUGPUStorageSpaceEstimate.hasRecordedPersistentDisk(stateRoot: root, fileManager: fileManager)
        if let metrics, !hasRecordedPersistentDisk {
            let requirement = StorageSpaceRequirement(
                sourceBytes: metrics.sourceDiskBytes,
                workingBytes: metrics.workingDiskBytes,
                downloadBytes: metrics.downloadBytes
            )
            guard capabilities.availableBytes >= requirement.floorBytes else {
                throw StorageLocationPolicyError.insufficientSpace(
                    volume: volumeLabel,
                    needed: requirement.floorBytes,
                    available: capabilities.availableBytes
                )
            }
            if capabilities.availableBytes < requirement.comfortBytes {
                warning = "\(volumeLabel) has \(format(bytes: capabilities.availableBytes)) free. The VM disk grows as you use it and can need up to \(format(bytes: requirement.comfortBytes))."
            }
        }

        return StorageLocationResolution(
            containerPath: container,
            stateRoot: root,
            capabilities: capabilities,
            spaceWarning: warning
        )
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

    /// Always renders something, unlike the reclaimable-space formatter, which
    /// returns nil when there is nothing worth reporting.
    static func format(bytes: Int64) -> String {
        guard bytes > 0 else { return "0 GB" }
        let gigabytes = Double(bytes) / 1_000_000_000
        if gigabytes < 0.1 {
            return "less than 0.1 GB"
        }
        return String(format: "%.1f GB", gigabytes)
    }
}

struct StorageLocationLaunchConfiguration: Equatable {
    let stateRoot: String?
    let environment: [String: String]

    /// The workspace used by the running VM, including the implicit default.
    /// Host result caches need a concrete path even when no override is sent.
    var resolvedStateRoot: URL? {
        guard unavailableReason == nil else { return nil }
        return QEMUGPUStorageSpaceEstimate.storageRootURL(environment: environment)
    }

    /// Why the stored choice could not be honored, when there was one.
    ///
    /// A chosen folder that fails validation must never quietly become the
    /// default: reset would then erase the default workspace while reporting
    /// success, and the VM the user meant to act on would sit untouched on a
    /// drive that is not plugged in. Callers refuse to start the launcher while
    /// this is set, so the fallback cannot happen behind the user's back.
    let unavailableReason: String?

    /// Publishes the chosen workspace to the launcher script.
    ///
    /// Unlike the shared folder, an inherited value is *kept*:
    /// `OMARCHY_QEMU_GPU_STATE_ROOT` is the documented development and test
    /// override, and the storage suite drives the whole library through it. A
    /// leaked value here only relocates VM data, so the override wins over the
    /// stored preference rather than being stripped for safety.
    static func make(
        baseEnvironment: [String: String],
        preference: StorageLocationPreference,
        metrics: BundledGuestMetrics?,
        probe: VolumeProbing = URLVolumeProbe(),
        volumeRootDetector: VolumeRootDetecting = FileManagerVolumeRootDetector(),
        fileManager: FileManager = .default
    ) -> Self {
        if let inherited = baseEnvironment[StorageLocationPolicy.environmentKey], !inherited.isEmpty {
            return Self(stateRoot: inherited, environment: baseEnvironment, unavailableReason: nil)
        }
        var environment = baseEnvironment
        guard let container = preference.containerPath else {
            return Self(stateRoot: nil, environment: environment, unavailableReason: nil)
        }
        do {
            let resolution = try StorageLocationPolicy.validate(
                container,
                metrics: metrics,
                probe: probe,
                volumeRootDetector: volumeRootDetector,
                fileManager: fileManager
            )
            environment[StorageLocationPolicy.environmentKey] = resolution.stateRoot
            return Self(stateRoot: resolution.stateRoot, environment: environment, unavailableReason: nil)
        } catch {
            fputs("[storage] \(error.localizedDescription); refusing to fall back to the default data folder\n", stderr)
            return Self(
                stateRoot: nil,
                environment: environment,
                unavailableReason: error.localizedDescription
            )
        }
    }
}

/// What the start menu shows for the data-location row.
struct StorageLocationMenuState: Equatable {
    let containerPath: String?
    let stateRoot: String?
    let displayPath: String?
    let volumeName: String?
    let isDefault: Bool
    let isExternal: Bool
    let problem: String?
    let warning: String?
    /// True when OMARCHY_QEMU_GPU_STATE_ROOT decided this location, overriding
    /// whatever the user picked. The menu must report the workspace a launch or
    /// reset will actually act on, not the one merely stored in preferences.
    let isEnvironmentOverride: Bool

    static let defaultLocation = Self(
        containerPath: nil,
        stateRoot: nil,
        displayPath: nil,
        volumeName: nil,
        isDefault: true,
        isExternal: false,
        problem: nil,
        warning: nil,
        isEnvironmentOverride: false
    )

    /// The workspace an override points at.
    ///
    /// The override is the documented development and test escape hatch and it
    /// beats the stored preference in `StorageLocationLaunchConfiguration`, so
    /// the launcher — not this policy — owns validating it. Reporting it
    /// unvalidated is deliberate: the alternative is a confirmation sheet that
    /// names one workspace while reset erases another.
    static func overriding(
        stateRoot: String,
        homeDirectory: String
    ) -> Self {
        Self(
            containerPath: stateRoot,
            stateRoot: stateRoot,
            displayPath: StorageLocationPolicy.displayPath(
                stateRoot,
                homeDirectory: homeDirectory
            ),
            volumeName: nil,
            isDefault: false,
            isExternal: false,
            problem: nil,
            warning: nil,
            isEnvironmentOverride: true
        )
    }

    static func make(
        preference: StorageLocationPreference,
        metrics: BundledGuestMetrics?,
        homeDirectory: String,
        environmentOverride: String? = nil,
        probe: VolumeProbing = URLVolumeProbe(),
        volumeRootDetector: VolumeRootDetecting = FileManagerVolumeRootDetector(),
        fileManager: FileManager = .default
    ) -> Self {
        if let environmentOverride, !environmentOverride.isEmpty {
            return .overriding(stateRoot: environmentOverride, homeDirectory: homeDirectory)
        }
        guard let container = preference.containerPath else { return .defaultLocation }
        do {
            let resolution = try StorageLocationPolicy.validate(
                container,
                metrics: metrics,
                probe: probe,
                volumeRootDetector: volumeRootDetector,
                fileManager: fileManager
            )
            return Self(
                containerPath: resolution.containerPath,
                stateRoot: resolution.stateRoot,
                displayPath: StorageLocationPolicy.displayPath(
                    resolution.stateRoot,
                    homeDirectory: homeDirectory
                ),
                volumeName: resolution.capabilities.volumeName,
                isDefault: false,
                isExternal: !resolution.capabilities.isInternal,
                problem: nil,
                warning: resolution.spaceWarning,
                isEnvironmentOverride: false
            )
        } catch {
            return Self(
                containerPath: container,
                stateRoot: nil,
                displayPath: StorageLocationPolicy.displayPath(
                    container,
                    homeDirectory: homeDirectory
                ),
                volumeName: nil,
                isDefault: false,
                isExternal: false,
                problem: error.localizedDescription,
                warning: nil,
                isEnvironmentOverride: false
            )
        }
    }
}
