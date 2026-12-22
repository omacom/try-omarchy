import Foundation
import Testing
@testable import OmarchyVMHelper

@Suite("Mac language and time zone preference store")
struct MacLanguageAndTimeZonePreferenceStoreTests {
    @Test("defaults to sharing Mac language and time zone")
    func defaultsToEnabled() {
        let suiteName = "MacLanguageAndTimeZonePreferenceStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MacLanguageAndTimeZonePreferenceStore(defaults: defaults)
        #expect(store.load() == .defaults)
        #expect(store.load().isEnabled)
    }

    @Test("persists preference round-trip and ignores corrupt or unknown payloads")
    func persistsAndValidates() throws {
        let suiteName = "MacLanguageAndTimeZonePreferenceStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MacLanguageAndTimeZonePreferenceStore(defaults: defaults)
        try store.save(MacLanguageAndTimeZonePreferences(isEnabled: false))
        #expect(store.load() == MacLanguageAndTimeZonePreferences(isEnabled: false))

        try store.save(MacLanguageAndTimeZonePreferences(isEnabled: true))
        #expect(store.load() == MacLanguageAndTimeZonePreferences(isEnabled: true))

        defaults.set(Data("not-json".utf8), forKey: MacLanguageAndTimeZonePreferenceStore.key)
        #expect(store.load() == .defaults)

        defaults.set(
            Data(#"{"schemaVersion":99,"isEnabled":false}"#.utf8),
            forKey: MacLanguageAndTimeZonePreferenceStore.key
        )
        #expect(store.load() == .defaults)
    }

    @Test("a non-private settings file rejects opt-out saves instead of silently dropping them")
    func saveThrowsWhenSettingsFileIsNotPrivate() throws {
        let fixture = try LauncherSettingsFixture()
        try fixture.markWorkspace()
        let contents = #"{"schemaVersion":1,"settings":{}}"#
        try fixture.writeSettingsFile(contents, permissions: 0o644)

        let store = MacLanguageAndTimeZonePreferenceStore(storage: fixture.vmSettings(legacy: false))
        #expect(throws: HelperError.self) {
            try store.save(MacLanguageAndTimeZonePreferences(isEnabled: false))
        }
        #expect(try String(contentsOf: fixture.settingsURL, encoding: .utf8) == contents)
        #expect(store.load() == .defaults)
    }
}

@Suite("Initial guest language")
struct LanguageLaunchConfigurationTests {
    @Test("the primary Mac language chooses a locale the guest seeds", arguments: [
        (["en-US"], "en_US.UTF-8"),
        (["en-TW", "zh-Hant"], "en_US.UTF-8"),
        (["en-KR", "ko"], "en_US.UTF-8"),
        (["zh-Hant"], "zh_TW.UTF-8"),
        (["zh-Hant-US"], "zh_TW.UTF-8"),
        (["zh-TW"], "zh_TW.UTF-8"),
        (["zh-HK"], "zh_TW.UTF-8"),
        (["zh-Hans"], "zh_CN.UTF-8"),
        (["zh-CN"], "zh_CN.UTF-8"),
        (["zh-SG"], "zh_CN.UTF-8"),
        (["ko"], "ko_KR.UTF-8"),
        (["ko-Kore-KR"], "ko_KR.UTF-8"),
        (["ja-JP"], "ja_JP.UTF-8"),
        (["ja-Jpan-JP"], "ja_JP.UTF-8"),
        (["en-US", "ja-JP"], "en_US.UTF-8"),
        (["fr-FR"], "en_US.UTF-8"),
        ([], "en_US.UTF-8"),
    ])
    func hostLanguage(languages: [String], expected: String) {
        let configuration = LanguageLaunchConfiguration.make(
            baseEnvironment: [
                LanguageLaunchConfiguration.environmentKey: "untrusted",
                LanguageLaunchConfiguration.hostTimeZoneKey: "0",
                "PATH": "/usr/bin",
            ],
            preferredLanguages: languages
        )
        #expect(configuration.environment[LanguageLaunchConfiguration.environmentKey] == expected)
        #expect(configuration.environment[LanguageLaunchConfiguration.hostTimeZoneKey] == "1")
        #expect(configuration.environment["PATH"] == "/usr/bin")
    }

    @Test("the primary Mac language is passed on its own")
    func macLanguage() {
        for (languages, expected) in [(["ja-JP"], "ja"), (["en-US", "ja-JP"], "en"), (["zh-Hant"], "zh")] {
            let configuration = LanguageLaunchConfiguration.make(
                baseEnvironment: [LanguageLaunchConfiguration.macLanguageKey: "untrusted"],
                preferredLanguages: languages
            )
            #expect(configuration.environment[LanguageLaunchConfiguration.macLanguageKey] == expected)
            #expect(configuration.environment[LanguageLaunchConfiguration.hostTimeZoneKey] == "1")
        }
    }

    @Test("disabling Mac language and time zone sharing omits locale and language and disables host time zone")
    func disabledSharing() {
        let configuration = LanguageLaunchConfiguration.make(
            baseEnvironment: [
                LanguageLaunchConfiguration.environmentKey: "ja_JP.UTF-8",
                LanguageLaunchConfiguration.macLanguageKey: "ja",
                LanguageLaunchConfiguration.hostTimeZoneKey: "1",
                "PATH": "/usr/bin",
            ],
            preferences: MacLanguageAndTimeZonePreferences(isEnabled: false),
            preferredLanguages: ["ja-JP"]
        )
        #expect(configuration.environment[LanguageLaunchConfiguration.environmentKey] == nil)
        #expect(configuration.environment[LanguageLaunchConfiguration.macLanguageKey] == nil)
        #expect(configuration.environment[LanguageLaunchConfiguration.hostTimeZoneKey] == "0")
        #expect(configuration.environment["PATH"] == "/usr/bin")
    }
}
