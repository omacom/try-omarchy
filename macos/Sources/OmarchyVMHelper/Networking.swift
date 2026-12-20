import Foundation
import Darwin
import SystemConfiguration

enum VMNetworkMode: String, Codable, CaseIterable {
    case nat, bridged
}

struct VMHostAllow: Codable, Equatable, Hashable, Sendable {
    var `protocol`: PortForwardProtocol
    var port: Int
}

struct VMNetworkPreferences: Equatable {
    var mode: VMNetworkMode = .nat
    var interface: String = ""
    var wifiCompatibility: Bool = false
    var bridgedSSH: Bool = false
    var hostIsolation: Bool = false
    var hostAllows: [VMHostAllow] = []
}

extension VMNetworkPreferences: Codable {
    enum CodingKeys: String, CodingKey {
        case mode, interface, wifiCompatibility, bridgedSSH, hostIsolation, hostAllows
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = try container.decodeIfPresent(VMNetworkMode.self, forKey: .mode) ?? .nat
        interface = try container.decodeIfPresent(String.self, forKey: .interface) ?? ""
        wifiCompatibility = try container.decodeIfPresent(Bool.self, forKey: .wifiCompatibility) ?? false
        bridgedSSH = try container.decodeIfPresent(Bool.self, forKey: .bridgedSSH) ?? false
        hostIsolation = try container.decodeIfPresent(Bool.self, forKey: .hostIsolation) ?? false
        hostAllows = try container.decodeIfPresent([VMHostAllow].self, forKey: .hostAllows) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encode(interface, forKey: .interface)
        try container.encode(wifiCompatibility, forKey: .wifiCompatibility)
        try container.encode(bridgedSSH, forKey: .bridgedSSH)
        try container.encode(hostIsolation, forKey: .hostIsolation)
        try container.encode(hostAllows, forKey: .hostAllows)
    }
}

struct VMNetworkPreferenceStore {
    static let key = "networkPreferences"
    let storage: any LauncherSettingsStorage

    init(storage: any LauncherSettingsStorage) { self.storage = storage }

    init(defaults: UserDefaults) { self.init(storage: defaults) }

    func load() -> VMNetworkPreferences {
        guard let data = storage.settingData(forKey: Self.key),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.version == 1 else { return VMNetworkPreferences() }
        var preferences = payload.preferences
        if (try? VMHostAllowPolicy.validate(preferences.hostAllows)) == nil {
            preferences.hostIsolation = false
            preferences.hostAllows = []
        }
        return preferences
    }

    func save(_ preferences: VMNetworkPreferences) throws {
        if preferences.mode == .bridged && !VMNetworkPolicy.validInterface(preferences.interface) {
            throw HelperError.io("Choose an available interface for bridged networking.")
        }
        try VMHostAllowPolicy.validate(preferences.hostAllows)
        try storage.setSettingData(JSONEncoder().encode(Payload(version: 1, preferences: preferences)), forKey: Self.key)
    }

    private struct Payload: Codable {
        let version: Int
        let preferences: VMNetworkPreferences
    }
}

enum VMNetworkPolicy {
    static let modeKey = "OMARCHY_NETWORK_MODE"
    static let interfaceKey = "OMARCHY_NETWORK_INTERFACE"
    static let compatibilityKey = "OMARCHY_NETWORK_WIFI_COMPATIBILITY"
    static let sshKey = "OMARCHY_NETWORK_BRIDGED_SSH"
    static let isolationKey = "OMARCHY_NETWORK_HOST_ISOLATION"
    static let allowKey = "OMARCHY_NETWORK_HOST_ALLOW"
    static let ownerKey = "OMARCHY_NETWORK_OWNER_PID"
    static let keys = [modeKey, interfaceKey, compatibilityKey, sshKey, isolationKey, allowKey, ownerKey]

    static var supportsWiFiCompatibility: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("net.link.bridge.use_dhcp_xid", &value, &size, nil, 0) == 0
            && size == MemoryLayout<Int32>.size
    }

    static func requiresWiFiCompatibility(isWiFi: Bool, supported: Bool) -> Bool {
        isWiFi && supported
    }

    static func validInterface(_ value: String) -> Bool {
        value.range(of: "^[A-Za-z][A-Za-z0-9]{0,31}\\z", options: .regularExpression) != nil
    }

    static func environment(base: [String: String], preferences: VMNetworkPreferences) -> [String: String] {
        var result = base
        for key in keys { result.removeValue(forKey: key) }
        result[modeKey] = preferences.mode.rawValue
        result[ownerKey] = String(ProcessInfo.processInfo.processIdentifier)
        if preferences.mode == .bridged {
            result[interfaceKey] = preferences.interface
            result[compatibilityKey] = preferences.wifiCompatibility ? "1" : "0"
            result[sshKey] = preferences.bridgedSSH ? "1" : "0"
            result.removeValue(forKey: PortForwardPolicy.environmentKey)
        } else if preferences.hostIsolation {
            result[isolationKey] = "1"
            if let encoded = try? VMHostAllowPolicy.encodedEnvironmentValue(for: preferences.hostAllows) {
                result[allowKey] = encoded
            }
        }
        return result
    }
}

enum VMHostAllowPolicyError: LocalizedError, Equatable {
    case invalidSyntax
    case invalidPort(Int)
    case duplicate(PortForwardProtocol, Int)
    case tooMany(maximum: Int)

    var errorDescription: String? {
        switch self {
        case .invalidSyntax:
            "Use protocol:port, such as tcp:8080 or udp:53."
        case .invalidPort(let port):
            "The Mac port must be between 1 and 65535 (received \(port))."
        case .duplicate(let transport, let port):
            "Mac \(transport.displayName) port \(port) is already allowed."
        case .tooMany(let maximum):
            "You can allow up to \(maximum) Mac ports."
        }
    }
}

enum VMHostAllowPolicy {
    static let maximumAllows = 32
    static let validPortRange = 1...65_535

    static func validate(_ allows: [VMHostAllow]) throws {
        guard allows.count <= maximumAllows else {
            throw VMHostAllowPolicyError.tooMany(maximum: maximumAllows)
        }
        var occupied = Set<VMHostAllow>()
        for allow in allows {
            guard validPortRange.contains(allow.port) else {
                throw VMHostAllowPolicyError.invalidPort(allow.port)
            }
            guard occupied.insert(allow).inserted else {
                throw VMHostAllowPolicyError.duplicate(allow.protocol, allow.port)
            }
        }
    }

    static func encodedEnvironmentValue(for allows: [VMHostAllow]) throws -> String? {
        try validate(allows)
        guard !allows.isEmpty else { return nil }
        return allows.map { "\($0.protocol.rawValue):\($0.port)" }.joined(separator: ";")
    }

    static func parseList(_ text: String) throws -> [VMHostAllow] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let parts = trimmed.split { $0 == "," || $0 == ";" || $0.isWhitespace }.map(String.init)
        let allows = try parts.map { part -> VMHostAllow in
            let pieces = part.split(separator: ":", maxSplits: 1).map(String.init)
            guard pieces.count == 2,
                  let transport = PortForwardProtocol(rawValue: pieces[0].lowercased()),
                  let port = Int(pieces[1]),
                  pieces[1] == String(port) else {
                throw VMHostAllowPolicyError.invalidSyntax
            }
            return VMHostAllow(protocol: transport, port: port)
        }
        try validate(allows)
        return allows
    }

    static func displayList(_ allows: [VMHostAllow]) -> String {
        allows.map { "\($0.protocol.rawValue):\($0.port)" }.joined(separator: ", ")
    }
}

struct VMBridgeInterface: Equatable {
    let name: String
    let title: String
    let isWiFi: Bool
}

enum VMBridgeInterfaces {
    static func available() -> [VMBridgeInterface] {
        guard let resources = Bundle.main.resourceURL else { return [] }
        let helper = resources.appendingPathComponent("network/omarchy-network-supervisor")
        let process = Process()
        let pipe = Pipe()
        process.executableURL = helper
        process.arguments = ["--interfaces"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return [] }
        let hostInterfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        return text.split(separator: "\n").map(String.init).filter(VMNetworkPolicy.validInterface).map { name in
            let host = hostInterfaces.first { (SCNetworkInterfaceGetBSDName($0) as String?) == name }
            let label = host.flatMap { SCNetworkInterfaceGetLocalizedDisplayName($0) as String? } ?? name
            let wifi = host.map { SCNetworkInterfaceGetInterfaceType($0) == kSCNetworkInterfaceTypeIEEE80211 } ?? false
            return VMBridgeInterface(name: name, title: "\(label) (\(name))", isWiFi: wifi)
        }
    }

    /// The interface bridged networking uses when none was chosen: the first
    /// listed, which the Networking settings select until someone picks one.
    static func unchosenDefault(in interfaces: [VMBridgeInterface]) -> VMBridgeInterface? {
        interfaces.first
    }
}

enum NetworkStartupFailure {
    static func message(standardError: String) -> String? {
        if standardError.contains("The selected bridge interface is unavailable.") {
            return "The selected network adapter is unavailable. Reconnect it, or open Networking and select another adapter or Shared connection (NAT), then try again."
        }
        if standardError.contains("Another bridged session is still active or finishing cleanup.") ||
            standardError.contains("Another bridged Try Omarchy session is active, or its lock is unavailable.") {
            return "Another bridged Omarchy VM is running or finishing shutdown. Shut it down and wait a moment, or choose NAT for this VM."
        }
        if standardError.contains("Bridged networking could not start.") {
            return "Bridged networking could not start. Shut down any bridged Omarchy VM, then use Set Up / Repair Networking, or choose NAT."
        }
        return nil
    }
}
