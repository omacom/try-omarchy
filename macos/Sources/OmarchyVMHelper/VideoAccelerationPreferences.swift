import Foundation

struct VideoAccelerationPreferences: Equatable {
    var isEnabled: Bool

    static let defaults = Self(isEnabled: false)
}

struct VideoAccelerationPreferenceStore {
    static let key = "videoAccelerationPreferences"
    static let schemaVersion = 1

    private let storage: any LauncherSettingsStorage

    init(storage: any LauncherSettingsStorage) {
        self.storage = storage
    }

    init(defaults: UserDefaults) {
        self.init(storage: defaults)
    }

    func load() -> VideoAccelerationPreferences {
        guard let data = storage.settingData(forKey: Self.key),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.schemaVersion == Self.schemaVersion else {
            return .defaults
        }
        return VideoAccelerationPreferences(isEnabled: payload.isEnabled)
    }

    func save(_ preferences: VideoAccelerationPreferences) {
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

struct VideoAccelerationLaunchConfiguration: Equatable {
    static let environmentKey = "OMARCHY_QEMU_GPU_VIDEO"

    let environment: [String: String]

    static func make(
        baseEnvironment: [String: String],
        preferences: VideoAccelerationPreferences
    ) -> Self {
        var environment = baseEnvironment
        environment[environmentKey] = preferences.isEnabled ? "1" : "0"
        return Self(environment: environment)
    }
}
