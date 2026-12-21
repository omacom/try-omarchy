import Foundation
import Testing
@testable import OmarchyVMHelper

@Suite("Accessibility trust")
struct AccessibilityTrustTests {
    private let mockSymbols = AccessibilityTrust.TargetSymbols(
        targetBundleIdentifierKey: "AXTrustedCheckOptionTargetBundleIdentifier",
        allApplicationsValue: "*"
    )

    @Test("resolves target symbols only when both symbols are present and non-empty")
    func targetSymbolResolution() {
        let resolved = AccessibilityTrust.resolveTargetSymbols { name in
            switch name {
            case "kAXTrustedCheckOptionTargetBundleIdentifier": "AXTrustedCheckOptionTargetBundleIdentifier"
            case "kAXTrustedCheckTargetAllApplications": "*"
            default: nil
            }
        }
        #expect(resolved == mockSymbols)

        #expect(AccessibilityTrust.resolveTargetSymbols { _ in nil } == nil)
        #expect(AccessibilityTrust.resolveTargetSymbols { name in
            name == "kAXTrustedCheckOptionTargetBundleIdentifier" ? "key" : nil
        } == nil)
        #expect(AccessibilityTrust.resolveTargetSymbols { name in
            name == "kAXTrustedCheckOptionTargetBundleIdentifier" ? "key" : ""
        } == nil)
    }

    @Test("checks all-applications trust when 27.3 symbols exist and falls back otherwise")
    func allApplicationsCheck() {
        var capturedOptions: [String: Any]?
        var legacyCalls = 0

        let trusted = AccessibilityTrust.isTrustedForAllApplications(
            symbols: mockSymbols,
            checkWithOptions: { options in
                capturedOptions = options
                return true
            },
            checkLegacy: {
                legacyCalls += 1
                return false
            }
        )
        #expect(trusted)
        #expect(capturedOptions?["AXTrustedCheckOptionTargetBundleIdentifier"] as? String == "*")
        #expect(legacyCalls == 0)

        let fallback = AccessibilityTrust.isTrustedForAllApplications(
            symbols: nil,
            checkWithOptions: { _ in
                Issue.record("checkWithOptions should not be called without 27.3 symbols")
                return false
            },
            checkLegacy: {
                legacyCalls += 1
                return true
            }
        )
        #expect(fallback)
        #expect(legacyCalls == 1)
    }

    @Test("distinguishes granted, per-app-only, and not-granted states")
    func trustStates() {
        #expect(AccessibilityTrust.state(
            symbols: mockSymbols,
            checkWithOptions: { _ in true },
            checkLegacy: { false }
        ) == .granted)

        #expect(AccessibilityTrust.state(
            symbols: mockSymbols,
            checkWithOptions: { _ in false },
            checkLegacy: { true }
        ) == .perAppOnly)

        #expect(AccessibilityTrust.state(
            symbols: mockSymbols,
            checkWithOptions: { _ in false },
            checkLegacy: { false }
        ) == .notGranted)

        #expect(AccessibilityTrust.state(
            symbols: nil,
            checkWithOptions: { _ in false },
            checkLegacy: { true }
        ) == .granted)

        #expect(AccessibilityTrust.state(
            symbols: nil,
            checkWithOptions: { _ in true },
            checkLegacy: { false }
        ) == .notGranted)
    }

    @Test("prompt includes target-all option when 27.3 symbols are present")
    func promptOptions() {
        var capturedWithSymbols: [String: Any]?
        _ = AccessibilityTrust.promptForAllApplications(
            symbols: mockSymbols,
            promptKey: "AXTrustedCheckOptionPrompt",
            checkWithOptions: {
                capturedWithSymbols = $0
                return false
            }
        )
        #expect(capturedWithSymbols?["AXTrustedCheckOptionPrompt"] as? Bool == true)
        #expect(capturedWithSymbols?["AXTrustedCheckOptionTargetBundleIdentifier"] as? String == "*")

        var capturedLegacy: [String: Any]?
        _ = AccessibilityTrust.promptForAllApplications(
            symbols: nil,
            promptKey: "AXTrustedCheckOptionPrompt",
            checkWithOptions: {
                capturedLegacy = $0
                return false
            }
        )
        #expect(capturedLegacy?["AXTrustedCheckOptionPrompt"] as? Bool == true)
        #expect(capturedLegacy?["AXTrustedCheckOptionTargetBundleIdentifier"] == nil)
    }

    @Test("resolves real runtime symbols on macOS 27.3 and newer")
    func runtimeSymbolsOnMacOS27_3() {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let symbols = AccessibilityTrust.resolveTargetSymbols()
        if version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3) {
            #expect(symbols == mockSymbols)
        } else {
            #expect(symbols == nil)
        }
        _ = AccessibilityTrust.state()
    }

    @Test("selects OS-version-specific permission naming across macOS 15 through 28")
    func permissionNaming() {
        let cases: [(OperatingSystemVersion, AccessibilityPermissionCopy.Naming, String)] = [
            (OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0), .accessibility, "Accessibility"),
            (OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0), .accessibility, "Accessibility"),
            (OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0), .accessibility, "Accessibility"),
            (OperatingSystemVersion(majorVersion: 26, minorVersion: 5, patchVersion: 0), .accessibility, "Accessibility"),
            (OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0), .deviceControlAndDataAccess, "Device Control and Data Access"),
            (OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1), .deviceControlAndDataAccess, "Device Control and Data Access"),
            (OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0), .systemAndAppProtectionOverride, "System & App Protection Override"),
            (OperatingSystemVersion(majorVersion: 27, minorVersion: 4, patchVersion: 0), .systemAndAppProtectionOverride, "System & App Protection Override"),
            (OperatingSystemVersion(majorVersion: 28, minorVersion: 0, patchVersion: 0), .systemAndAppProtectionOverride, "System & App Protection Override"),
        ]
        for (version, expectedNaming, expectedPane) in cases {
            #expect(AccessibilityPermissionCopy.naming(for: version) == expectedNaming)
            #expect(AccessibilityPermissionCopy.paneName(for: version) == expectedPane)
        }
    }

    @Test("CLI bridge error matches the OS permission pane and per-app-only state")
    func commandSuperErrors() {
        let macOS15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
        let macOS27_1 = OperatingSystemVersion(majorVersion: 27, minorVersion: 1, patchVersion: 0)
        let macOS27_3 = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)

        let err15 = AccessibilityPermissionCopy.commandSuperError(for: .notGranted, osVersion: macOS15)
        #expect(err15.contains("Accessibility"))

        let err27_1 = AccessibilityPermissionCopy.commandSuperError(for: .notGranted, osVersion: macOS27_1)
        #expect(err27_1.contains("Device Control and Data Access"))

        let err27_3 = AccessibilityPermissionCopy.commandSuperError(for: .notGranted, osVersion: macOS27_3)
        #expect(err27_3.contains("System & App Protection Override"))
        #expect(err27_3.contains("not Accessibility"))
        #expect(err27_3.contains("Override System Protections"))

        let perApp = AccessibilityPermissionCopy.commandSuperError(for: .perAppOnly, osVersion: macOS27_3)
        #expect(perApp.contains("selected apps"))
        #expect(perApp.contains("System & App Protection Override"))
        #expect(perApp.contains("Control Your Entire Mac and All Apps"))
    }
}
