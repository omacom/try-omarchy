import Foundation

enum LockdownNetworkMode: String, Codable, CaseIterable, Equatable {
    case offline
    case isolated
}

struct LockdownConfigurationError: Error, Equatable, LocalizedError {
    let message: String

    var errorDescription: String? { message }
}

struct LockdownPreferences: Equatable {
    var isEnabled: Bool
    var networkMode: LockdownNetworkMode

    static let defaults = Self(isEnabled: false, networkMode: .offline)
    static let failClosed = Self(isEnabled: true, networkMode: .offline)

    var activeNetwork: LockdownNetworkMode? {
        isEnabled ? networkMode : nil
    }

    static func resolve(
        stored: LockdownPreferenceLoadResult,
        environment: [String: String]
    ) -> Result<LockdownPreferences, LockdownConfigurationError> {
        var resolved: LockdownPreferences
        switch stored {
        case .absent:
            resolved = .defaults
        case .valid(let preferences):
            resolved = preferences
        case .invalid(let reason):
            return .failure(LockdownConfigurationError(message: reason))
        }

        if let rawFlag = environment[LockdownLaunchConfiguration.environmentKey], !rawFlag.isEmpty {
            switch rawFlag {
            case "1":
                resolved.isEnabled = true
            case "0":
                break
            default:
                return .failure(LockdownConfigurationError(
                    message: "\(LockdownLaunchConfiguration.environmentKey) must be 0 or 1, not \"\(rawFlag)\"."
                ))
            }
        }

        if let rawNetwork = environment[LockdownLaunchConfiguration.networkEnvironmentKey], !rawNetwork.isEmpty {
            guard let mode = LockdownNetworkMode(rawValue: rawNetwork) else {
                return .failure(LockdownConfigurationError(
                    message: "\(LockdownLaunchConfiguration.networkEnvironmentKey) must be offline or isolated, not \"\(rawNetwork)\"."
                ))
            }
            resolved.networkMode = mode
        }

        return .success(resolved)
    }
}

enum LockdownPreferenceLoadResult: Equatable {
    case absent
    case valid(LockdownPreferences)
    case invalid(reason: String)

    var preferences: LockdownPreferences {
        switch self {
        case .absent:
            return .defaults
        case .valid(let preferences):
            return preferences
        case .invalid:
            return .failClosed
        }
    }
}

struct LockdownPreferenceStore {
    static let key = "lockdownPreferences"
    static let schemaVersion = 1

    private let storage: any LauncherSettingsStorage

    init(storage: any LauncherSettingsStorage) {
        self.storage = storage
    }

    init(defaults: UserDefaults) {
        self.init(storage: defaults)
    }

    func loadResult() -> LockdownPreferenceLoadResult {
        if let untrusted = storage.untrustedReason {
            return .invalid(reason: "Lockdown Mode settings cannot be trusted: \(untrusted)")
        }
        guard let data = storage.settingData(forKey: Self.key) else {
            return .absent
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            return .invalid(reason: "Saved Lockdown Mode settings are unreadable. Reset or re-save them in Security before launching.")
        }
        guard payload.schemaVersion == Self.schemaVersion else {
            return .invalid(reason: "Saved Lockdown Mode settings were written by a newer version (schema \(payload.schemaVersion)).")
        }
        guard let networkMode = LockdownNetworkMode(rawValue: payload.networkMode) else {
            return .invalid(reason: "Saved Lockdown Mode network setting \"\(payload.networkMode)\" is unrecognized.")
        }
        return .valid(LockdownPreferences(isEnabled: payload.isEnabled, networkMode: networkMode))
    }

    func load() -> LockdownPreferences {
        loadResult().preferences
    }

    func problem() -> String? {
        if case .invalid(let reason) = loadResult() {
            return reason
        }
        return nil
    }

    @discardableResult
    func save(_ preferences: LockdownPreferences) -> String? {
        let payload = Payload(
            schemaVersion: Self.schemaVersion,
            isEnabled: preferences.isEnabled,
            networkMode: preferences.networkMode.rawValue
        )
        do {
            let data = try JSONEncoder().encode(payload)
            try storage.setSettingData(data, forKey: Self.key)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private struct Payload: Codable {
        let schemaVersion: Int
        let isEnabled: Bool
        let networkMode: String
    }
}

struct LockdownLaunchConfiguration: Equatable {
    static let environmentKey = "OMARCHY_QEMU_GPU_LOCKDOWN"
    static let networkEnvironmentKey = "OMARCHY_QEMU_GPU_LOCKDOWN_NETWORK"

    let environment: [String: String]

    static func make(
        baseEnvironment: [String: String],
        preferences: LockdownPreferences
    ) -> Self {
        var environment = baseEnvironment
        environment[environmentKey] = preferences.isEnabled ? "1" : "0"
        if preferences.isEnabled {
            environment[networkEnvironmentKey] = preferences.networkMode.rawValue
            stripHostIntegrations(from: &environment)
        } else {
            environment.removeValue(forKey: networkEnvironmentKey)
        }
        return Self(environment: environment)
    }

    static func stripHostIntegrations(from environment: inout [String: String]) {
        for key in [
            SharedFolderPolicy.environmentKey,
            USBPassthroughPolicy.environmentKey,
            FIDODevicePolicy.environmentKey,
            PortForwardPolicy.environmentKey,
            AudioLaunchConfiguration.inheritedSDLDeviceNameKey,
            AudioLaunchConfiguration.outputDeviceNameKey,
            AudioLaunchConfiguration.inputDeviceNameKey,
            LanguageLaunchConfiguration.environmentKey,
            LanguageLaunchConfiguration.macLanguageKey,
        ] {
            environment.removeValue(forKey: key)
        }
        for key in VMNetworkPolicy.keys {
            environment.removeValue(forKey: key)
        }
        environment[VMRunBridges.environmentKey] = ""
    }
}
