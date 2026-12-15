import Foundation

struct MacLanguageAndTimeZonePreferences: Equatable {
    var isEnabled: Bool

    static let defaults = Self(isEnabled: true)
}

final class MacLanguageAndTimeZonePreferenceStore {
    static let key = "macLanguageAndTimeZone"
    static let schemaVersion = 1

    private let storage: any LauncherSettingsStorage

    init(storage: any LauncherSettingsStorage) {
        self.storage = storage
    }

    convenience init(defaults: UserDefaults) {
        self.init(storage: defaults)
    }

    func load() -> MacLanguageAndTimeZonePreferences {
        guard let data = storage.settingData(forKey: Self.key),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.schemaVersion == Self.schemaVersion else {
            return .defaults
        }
        return MacLanguageAndTimeZonePreferences(isEnabled: payload.isEnabled)
    }

    func save(_ preferences: MacLanguageAndTimeZonePreferences) {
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

/// The guest locales try-omarchy seeds at first boot (try-omarchy-locale).
enum GuestLocaleCatalog {
    /// Use the primary macOS language, not its region or a secondary preferred
    /// language. Only return locales the launcher accepts.
    static func initialLocale(preferredLanguages: [String]) -> String {
        let language = Locale.Language(identifier: preferredLanguages.first ?? "en")
        if language.languageCode?.identifier == "ko" { return "ko_KR.UTF-8" }
        if language.languageCode?.identifier == "ja" { return "ja_JP.UTF-8" }
        guard language.languageCode?.identifier == "zh" else { return "en_US.UTF-8" }
        return language.script?.identifier == "Hant" ? "zh_TW.UTF-8" : "zh_CN.UTF-8"
    }
}

struct LanguageLaunchConfiguration: Equatable {
    static let environmentKey = "OMARCHY_QEMU_GPU_LOCALE"
    /// The primary Mac language. It never changes the guest's LANG.
    static let macLanguageKey = "OMARCHY_QEMU_GPU_MAC_LANGUAGE"
    static let hostTimeZoneKey = "OMARCHY_QEMU_GPU_HOST_TIMEZONE"

    let environment: [String: String]

    static func make(
        baseEnvironment: [String: String],
        preferences: MacLanguageAndTimeZonePreferences = .defaults,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> Self {
        var environment = baseEnvironment
        environment.removeValue(forKey: environmentKey)
        environment.removeValue(forKey: macLanguageKey)
        environment.removeValue(forKey: hostTimeZoneKey)
        guard preferences.isEnabled else {
            environment[hostTimeZoneKey] = "0"
            return Self(environment: environment)
        }
        if let code = Locale.Language(identifier: preferredLanguages.first ?? "en").languageCode?.identifier,
           (2...3).contains(code.count), code.allSatisfy({ ("a"..."z").contains($0) }) {
            environment[macLanguageKey] = code
        }
        environment[environmentKey] = GuestLocaleCatalog.initialLocale(preferredLanguages: preferredLanguages)
        environment[hostTimeZoneKey] = "1"
        return Self(environment: environment)
    }
}
