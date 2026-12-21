import ApplicationServices
import Darwin
import Foundation

enum AccessibilityTrustState: Equatable {
    case granted
    case perAppOnly
    case notGranted

    var isGranted: Bool { self == .granted }
}

enum AccessibilityTrust {
    struct TargetSymbols: Equatable {
        let targetBundleIdentifierKey: String
        let allApplicationsValue: String
    }

    static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )!

    // Resolve macOS 27.3's target-scoping constants dynamically so builds on
    // older SDKs and the macOS 15.0 deployment target keep compiling and linking.
    private static let runtimeTargetSymbols: TargetSymbols? = resolveTargetSymbols()

    static func resolveTargetSymbols(
        lookup: (String) -> String? = resolveCFStringSymbol
    ) -> TargetSymbols? {
        guard let key = lookup("kAXTrustedCheckOptionTargetBundleIdentifier"),
              !key.isEmpty,
              let allApps = lookup("kAXTrustedCheckTargetAllApplications"),
              !allApps.isEmpty
        else { return nil }
        return TargetSymbols(
            targetBundleIdentifierKey: key,
            allApplicationsValue: allApps
        )
    }

    static func isTrustedForAllApplications(
        symbols: TargetSymbols? = runtimeTargetSymbols,
        checkWithOptions: ([String: Any]) -> Bool = { AXIsProcessTrustedWithOptions($0 as CFDictionary) },
        checkLegacy: () -> Bool = { AXIsProcessTrusted() }
    ) -> Bool {
        if let symbols {
            return checkWithOptions([
                symbols.targetBundleIdentifierKey: symbols.allApplicationsValue,
            ])
        }
        return checkLegacy()
    }

    static func state(
        symbols: TargetSymbols? = runtimeTargetSymbols,
        checkWithOptions: ([String: Any]) -> Bool = { AXIsProcessTrustedWithOptions($0 as CFDictionary) },
        checkLegacy: () -> Bool = { AXIsProcessTrusted() }
    ) -> AccessibilityTrustState {
        if let symbols {
            if checkWithOptions([
                symbols.targetBundleIdentifierKey: symbols.allApplicationsValue,
            ]) {
                return .granted
            }
            return checkLegacy() ? .perAppOnly : .notGranted
        }
        return checkLegacy() ? .granted : .notGranted
    }

    @discardableResult
    static func promptForAllApplications(
        symbols: TargetSymbols? = runtimeTargetSymbols,
        promptKey: String = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String,
        checkWithOptions: ([String: Any]) -> Bool = { AXIsProcessTrustedWithOptions($0 as CFDictionary) }
    ) -> Bool {
        var options: [String: Any] = [promptKey: true]
        if let symbols {
            options[symbols.targetBundleIdentifierKey] = symbols.allApplicationsValue
        }
        return checkWithOptions(options)
    }

    static func resolveCFStringSymbol(_ name: String) -> String? {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let symbol = dlsym(rtldDefault, name) else { return nil }
        let pointer = symbol.assumingMemoryBound(to: Unmanaged<CFString>?.self)
        return pointer.pointee?.takeUnretainedValue() as String?
    }
}

enum AccessibilityPermissionCopy {
    enum Naming: Equatable {
        case accessibility
        case deviceControlAndDataAccess
        case systemAndAppProtectionOverride
    }

    static func naming(
        for version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Naming {
        if version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3) {
            return .systemAndAppProtectionOverride
        }
        if version.majorVersion == 27 {
            return .deviceControlAndDataAccess
        }
        return .accessibility
    }

    static func paneName(
        for version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        switch naming(for: version) {
        case .accessibility:
            return "Accessibility"
        case .deviceControlAndDataAccess:
            return "Device Control and Data Access"
        case .systemAndAppProtectionOverride:
            return "System & App Protection Override"
        }
    }

    static func commandSuperError(
        for state: AccessibilityTrustState,
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        let pane = paneName(for: osVersion)
        switch state {
        case .perAppOnly:
            return "\(pane) is only granted for selected apps; focused Command-key capture requires access to control all apps. In System Settings > Privacy & Security > \(pane), choose Override System Protections (Control Your Entire Mac and All Apps), then retry"
        case .notGranted, .granted:
            switch naming(for: osVersion) {
            case .systemAndAppProtectionOverride:
                return "\(pane) permission is required for focused Command-key capture; allow Try Omarchy under System Settings > Privacy & Security > \(pane) (not Accessibility) and choose Override System Protections, then retry"
            case .deviceControlAndDataAccess, .accessibility:
                return "\(pane) permission is required for focused Command-key capture; grant it in System Settings > Privacy & Security > \(pane), then retry"
            }
        }
    }
}
