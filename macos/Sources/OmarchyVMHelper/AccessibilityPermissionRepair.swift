import Foundation

enum AccessibilityPermissionRepair {
    /// Remove only this app's Accessibility decision before asking macOS to
    /// register the currently installed code. This repairs TCC records left
    /// behind when an older or ad-hoc-signed app was replaced.
    static func resetStaleEntry(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        tccutilURL: URL = URL(fileURLWithPath: "/usr/bin/tccutil")
    ) -> Bool {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return false }
        let resetAccessibility = runReset(
            service: "Accessibility",
            bundleIdentifier: bundleIdentifier,
            tccutilURL: tccutilURL
        )
        // macOS 27.3 tracks per-app grants under AccessibilityPerTarget; ignore
        // failures on older macOS releases where that service does not exist.
        _ = runReset(
            service: "AccessibilityPerTarget",
            bundleIdentifier: bundleIdentifier,
            tccutilURL: tccutilURL
        )
        return resetAccessibility
    }

    private static func runReset(
        service: String,
        bundleIdentifier: String,
        tccutilURL: URL
    ) -> Bool {
        let process = Process()
        process.executableURL = tccutilURL
        process.arguments = ["reset", service, bundleIdentifier]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationReason == .exit && process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
