import Foundation
import Testing
@testable import OmarchyVMHelper

@Suite("Video Acceleration preferences")
struct VideoAccelerationPreferenceStoreTests {
    @Test("Video acceleration is off until the user turns it on")
    func defaultsToOff() {
        let fixture = DefaultsFixture()

        #expect(fixture.store.load() == .defaults)
        #expect(!fixture.store.load().isEnabled)
    }

    @Test("Video acceleration choice persists")
    func savesChoice() {
        let fixture = DefaultsFixture()
        fixture.store.save(VideoAccelerationPreferences(isEnabled: true))

        let enabled = VideoAccelerationPreferenceStore(defaults: fixture.defaults)
        #expect(enabled.load() == VideoAccelerationPreferences(isEnabled: true))

        enabled.save(VideoAccelerationPreferences(isEnabled: false))
        let disabled = VideoAccelerationPreferenceStore(defaults: fixture.defaults)
        #expect(disabled.load() == VideoAccelerationPreferences(isEnabled: false))
    }

    @Test("Invalid or future preferences fail safely")
    func invalidPreferencesUseDefault() throws {
        let fixture = DefaultsFixture()
        fixture.defaults.set(Data("junk".utf8), forKey: VideoAccelerationPreferenceStore.key)
        #expect(fixture.store.load() == .defaults)

        let future = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": VideoAccelerationPreferenceStore.schemaVersion + 1,
            "isEnabled": true,
        ])
        fixture.defaults.set(future, forKey: VideoAccelerationPreferenceStore.key)
        #expect(fixture.store.load() == .defaults)
    }

    private final class DefaultsFixture {
        let suiteName = "VideoAccelerationPreferenceStoreTests.\(UUID().uuidString)"
        let defaults: UserDefaults
        let store: VideoAccelerationPreferenceStore

        init() {
            defaults = UserDefaults(suiteName: suiteName)!
            defaults.removePersistentDomain(forName: suiteName)
            store = VideoAccelerationPreferenceStore(defaults: defaults)
        }

        deinit {
            defaults.removePersistentDomain(forName: suiteName)
        }
    }
}

@Suite("Video Acceleration launch configuration")
struct VideoAccelerationLaunchConfigurationTests {
    @Test("Publishes video acceleration choice and replaces inherited values")
    func publishesChoice() {
        let inherited = [
            "KEEP_ME": "yes",
            VideoAccelerationLaunchConfiguration.environmentKey: "invalid",
        ]

        let enabled = VideoAccelerationLaunchConfiguration.make(
            baseEnvironment: inherited,
            preferences: VideoAccelerationPreferences(isEnabled: true)
        )
        #expect(enabled.environment["KEEP_ME"] == "yes")
        #expect(enabled.environment[VideoAccelerationLaunchConfiguration.environmentKey] == "1")

        let disabled = VideoAccelerationLaunchConfiguration.make(
            baseEnvironment: inherited,
            preferences: VideoAccelerationPreferences(isEnabled: false)
        )
        #expect(disabled.environment["KEEP_ME"] == "yes")
        #expect(disabled.environment[VideoAccelerationLaunchConfiguration.environmentKey] == "0")
    }
}
