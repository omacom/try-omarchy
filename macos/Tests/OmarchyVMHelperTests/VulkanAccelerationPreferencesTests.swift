import Foundation
import Testing
@testable import OmarchyVMHelper

@Suite("Vulkan GPU preferences")
struct VulkanAccelerationPreferenceStoreTests {
    @Test("Vulkan GPU acceleration is off until the user turns it on")
    func defaultsToOff() {
        let fixture = DefaultsFixture()

        #expect(fixture.store.load() == .defaults)
        #expect(!fixture.store.load().isEnabled)
    }

    @Test("Vulkan GPU acceleration choice persists")
    func savesChoice() {
        let fixture = DefaultsFixture()
        fixture.store.save(VulkanAccelerationPreferences(isEnabled: true))

        let enabled = VulkanAccelerationPreferenceStore(defaults: fixture.defaults)
        #expect(enabled.load() == VulkanAccelerationPreferences(isEnabled: true))

        enabled.save(VulkanAccelerationPreferences(isEnabled: false))
        let disabled = VulkanAccelerationPreferenceStore(defaults: fixture.defaults)
        #expect(disabled.load() == VulkanAccelerationPreferences(isEnabled: false))
    }

    @Test("Invalid or future preferences fail safely")
    func invalidPreferencesUseDefault() throws {
        let fixture = DefaultsFixture()
        fixture.defaults.set(Data("junk".utf8), forKey: VulkanAccelerationPreferenceStore.key)
        #expect(fixture.store.load() == .defaults)

        let future = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": VulkanAccelerationPreferenceStore.schemaVersion + 1,
            "isEnabled": true,
        ])
        fixture.defaults.set(future, forKey: VulkanAccelerationPreferenceStore.key)
        #expect(fixture.store.load() == .defaults)
    }

    private final class DefaultsFixture {
        let suiteName = "VulkanAccelerationPreferenceStoreTests.\(UUID().uuidString)"
        let defaults: UserDefaults
        let store: VulkanAccelerationPreferenceStore

        init() {
            defaults = UserDefaults(suiteName: suiteName)!
            defaults.removePersistentDomain(forName: suiteName)
            store = VulkanAccelerationPreferenceStore(defaults: defaults)
        }

        deinit {
            defaults.removePersistentDomain(forName: suiteName)
        }
    }
}

@Suite("Vulkan GPU policy and launch configuration")
struct VulkanAccelerationPolicyTests {
    @Test("Gates support to macOS 26+ when KosmicKrisp is bundled")
    func gatesSupportByOSAndDriver() {
        let macOS15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 7, patchVersion: 0)
        let macOS26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)
        let macOS27 = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)

        #expect(!VulkanAccelerationPolicy.isSupported(osVersion: macOS15, runtimeHasKosmicKrisp: true))
        #expect(VulkanAccelerationPolicy.unavailableReason(osVersion: macOS15, runtimeHasKosmicKrisp: true)
            == "Requires macOS 26 or newer.")

        #expect(!VulkanAccelerationPolicy.isSupported(osVersion: macOS26, runtimeHasKosmicKrisp: false))
        #expect(VulkanAccelerationPolicy.unavailableReason(osVersion: macOS26, runtimeHasKosmicKrisp: false)
            == "This build does not include the KosmicKrisp Vulkan driver.")

        #expect(VulkanAccelerationPolicy.isSupported(osVersion: macOS26, runtimeHasKosmicKrisp: true))
        #expect(VulkanAccelerationPolicy.unavailableReason(osVersion: macOS26, runtimeHasKosmicKrisp: true) == nil)
        #expect(VulkanAccelerationPolicy.isSupported(osVersion: macOS27, runtimeHasKosmicKrisp: true))
    }

    @Test("Detects bundled KosmicKrisp files and rejects symlinks or incomplete sets")
    func detectsBundledRuntimeFiles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("omarchy-vulkan-bundle-\(UUID().uuidString).bundle", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": "dev.tryomarchy.test.vulkan"]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: root.appendingPathComponent("Contents/Info.plist"))

        let bundle = try #require(Bundle(url: root))
        #expect(!VulkanAccelerationPolicy.runtimeHasKosmicKrisp(bundle: bundle))

        let required = [
            VulkanAccelerationPolicy.vulkanLoaderRelativePath,
            VulkanAccelerationPolicy.kosmicKrispRelativePath,
            VulkanAccelerationPolicy.kosmicKrispICDRelativePath,
        ]
        for relative in required {
            let file = resources.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: file)
        }
        #expect(VulkanAccelerationPolicy.runtimeHasKosmicKrisp(bundle: bundle))

        let driver = resources.appendingPathComponent(VulkanAccelerationPolicy.kosmicKrispRelativePath)
        try FileManager.default.removeItem(at: driver)
        #expect(!VulkanAccelerationPolicy.runtimeHasKosmicKrisp(bundle: bundle))

        let outside = root.appendingPathComponent("outside.dylib")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: driver, withDestinationURL: outside)
        #expect(!VulkanAccelerationPolicy.runtimeHasKosmicKrisp(bundle: bundle))
    }

    @Test("Publishes choice only when supported and replaces inherited values")
    func publishesChoice() {
        let inherited = [
            "KEEP_ME": "yes",
            VulkanAccelerationLaunchConfiguration.environmentKey: "invalid",
        ]

        let enabledSupported = VulkanAccelerationLaunchConfiguration.make(
            baseEnvironment: inherited,
            preferences: VulkanAccelerationPreferences(isEnabled: true),
            isSupported: true
        )
        #expect(enabledSupported.environment["KEEP_ME"] == "yes")
        #expect(enabledSupported.environment[VulkanAccelerationLaunchConfiguration.environmentKey] == "1")

        let enabledUnsupported = VulkanAccelerationLaunchConfiguration.make(
            baseEnvironment: inherited,
            preferences: VulkanAccelerationPreferences(isEnabled: true),
            isSupported: false
        )
        #expect(enabledUnsupported.environment[VulkanAccelerationLaunchConfiguration.environmentKey] == "0")

        let disabled = VulkanAccelerationLaunchConfiguration.make(
            baseEnvironment: inherited,
            preferences: VulkanAccelerationPreferences(isEnabled: false),
            isSupported: true
        )
        #expect(disabled.environment["KEEP_ME"] == "yes")
        #expect(disabled.environment[VulkanAccelerationLaunchConfiguration.environmentKey] == "0")
    }
}
