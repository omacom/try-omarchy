import Foundation

struct VulkanAccelerationPreferences: Equatable {
    var isEnabled: Bool

    static let defaults = Self(isEnabled: false)
}

struct VulkanAccelerationPreferenceStore {
    static let key = "vulkanAccelerationPreferences"
    static let schemaVersion = 1

    private let storage: any LauncherSettingsStorage

    init(storage: any LauncherSettingsStorage) {
        self.storage = storage
    }

    init(defaults: UserDefaults) {
        self.init(storage: defaults)
    }

    func load() -> VulkanAccelerationPreferences {
        guard let data = storage.settingData(forKey: Self.key),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.schemaVersion == Self.schemaVersion else {
            return .defaults
        }
        return VulkanAccelerationPreferences(isEnabled: payload.isEnabled)
    }

    func save(_ preferences: VulkanAccelerationPreferences) {
        let payload = Payload(
            schemaVersion: Self.schemaVersion,
            isEnabled: preferences.isEnabled
        )
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? storage.setSettingData(data, forKey: Self.key)
    }

    private struct Payload: Codable {
        let schemaVersion: Int
        let isEnabled: Bool
    }
}

enum VulkanAccelerationPolicy {
    static let minimumMacOSMajor = 26
    static let vulkanLoaderRelativePath = "runtime/lib/libvulkan.1.dylib"
    static let kosmicKrispRelativePath = "runtime/lib/libvulkan_kosmickrisp.dylib"
    static let kosmicKrispICDRelativePath = "runtime/share/vulkan/icd.d/kosmickrisp_mesa_icd.json"

    static func runtimeHasKosmicKrisp(bundle: Bundle = .main) -> Bool {
        guard let resourceURL = bundle.resourceURL else { return false }
        return [
            vulkanLoaderRelativePath,
            kosmicKrispRelativePath,
            kosmicKrispICDRelativePath,
        ].allSatisfy { relative in
            FactoryImageStore.isRegularFile(resourceURL.appendingPathComponent(relative))
        }
    }

    static func isSupported(
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        runtimeHasKosmicKrisp: Bool = runtimeHasKosmicKrisp()
    ) -> Bool {
        osVersion.majorVersion >= minimumMacOSMajor && runtimeHasKosmicKrisp
    }

    static func unavailableReason(
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        runtimeHasKosmicKrisp: Bool = runtimeHasKosmicKrisp()
    ) -> String? {
        if osVersion.majorVersion < minimumMacOSMajor {
            return "Requires macOS \(minimumMacOSMajor) or newer."
        }
        if !runtimeHasKosmicKrisp {
            return "This build does not include the KosmicKrisp Vulkan driver."
        }
        return nil
    }
}

struct VulkanAccelerationLaunchConfiguration: Equatable {
    static let environmentKey = "OMARCHY_QEMU_GPU_VULKAN"

    let environment: [String: String]

    static func make(
        baseEnvironment: [String: String],
        preferences: VulkanAccelerationPreferences,
        isSupported: Bool = VulkanAccelerationPolicy.isSupported()
    ) -> Self {
        var environment = baseEnvironment
        environment[environmentKey] = (preferences.isEnabled && isSupported) ? "1" : "0"
        return Self(environment: environment)
    }
}
