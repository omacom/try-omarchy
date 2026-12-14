import Foundation
import Darwin
import SystemConfiguration

enum VMNetworkMode: String, Codable, CaseIterable {
    case nat, bridged, join
}

enum VMNetworkAddressing: String, Codable, Equatable {
    case dhcp, manual
}

struct VMNetworkPreferences: Codable, Equatable {
    var mode: VMNetworkMode = .nat
    var interface: String = ""
    var wifiCompatibility: Bool = false
    var bridgedSSH: Bool = false
    var addressing: VMNetworkAddressing = .manual
    var address: String = ""
    var prefix: Int = 24
    var gateway: String = ""
    var dns: [String] = []

    init(mode: VMNetworkMode = .nat, interface: String = "", wifiCompatibility: Bool = false,
         bridgedSSH: Bool = false, addressing: VMNetworkAddressing = .manual, address: String = "",
         prefix: Int = 24, gateway: String = "", dns: [String] = []) {
        self.mode = mode
        self.interface = interface
        self.wifiCompatibility = wifiCompatibility
        self.bridgedSSH = bridgedSSH
        self.addressing = addressing
        self.address = address
        self.prefix = prefix
        self.gateway = gateway
        self.dns = dns
    }

    private enum CodingKeys: String, CodingKey {
        case mode, interface, wifiCompatibility, bridgedSSH, addressing, address, prefix, gateway, dns
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = try container.decodeIfPresent(VMNetworkMode.self, forKey: .mode) ?? .nat
        interface = try container.decodeIfPresent(String.self, forKey: .interface) ?? ""
        wifiCompatibility = try container.decodeIfPresent(Bool.self, forKey: .wifiCompatibility) ?? false
        bridgedSSH = try container.decodeIfPresent(Bool.self, forKey: .bridgedSSH) ?? false
        addressing = try container.decodeIfPresent(VMNetworkAddressing.self, forKey: .addressing) ?? .manual
        address = try container.decodeIfPresent(String.self, forKey: .address) ?? ""
        prefix = try container.decodeIfPresent(Int.self, forKey: .prefix) ?? 24
        gateway = try container.decodeIfPresent(String.self, forKey: .gateway) ?? ""
        dns = try container.decodeIfPresent([String].self, forKey: .dns) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encode(interface, forKey: .interface)
        try container.encode(wifiCompatibility, forKey: .wifiCompatibility)
        try container.encode(bridgedSSH, forKey: .bridgedSSH)
        try container.encode(addressing, forKey: .addressing)
        try container.encode(address, forKey: .address)
        try container.encode(prefix, forKey: .prefix)
        try container.encode(gateway, forKey: .gateway)
        try container.encode(dns, forKey: .dns)
    }
}

struct VMNetworkPreferenceStore {
    static let key = "networkPreferences"
    let storage: any LauncherSettingsStorage

    init(storage: any LauncherSettingsStorage) { self.storage = storage }

    init(defaults: UserDefaults) { self.init(storage: defaults) }

    func load() -> VMNetworkPreferences {
        guard let data = storage.settingData(forKey: Self.key) else { return VMNetworkPreferences() }
        if let payload = try? JSONDecoder().decode(Payload.self, from: data), payload.version == 1 {
            return payload.preferences
        }
        // A broken join payload must not come back as NAT.
        if Self.storedMode(data) == VMNetworkMode.join.rawValue {
            return VMNetworkPreferences(mode: .join)
        }
        return VMNetworkPreferences()
    }

    private static func storedMode(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let preferences = object["preferences"] as? [String: Any] else { return nil }
        return preferences["mode"] as? String
    }

    func save(_ preferences: VMNetworkPreferences) throws {
        switch preferences.mode {
        case .bridged:
            if !VMNetworkPolicy.validInterface(preferences.interface) {
                throw HelperError.io("Choose an available interface for bridged networking.")
            }
        case .join:
            var normalized = preferences
            normalized.interface = preferences.interface.trimmingCharacters(in: .whitespacesAndNewlines)
            normalized.address = preferences.address.trimmingCharacters(in: .whitespacesAndNewlines)
            normalized.gateway = preferences.gateway.trimmingCharacters(in: .whitespacesAndNewlines)
            normalized.dns = preferences.dns.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let bridgeAddress = VMHostBridges.available().first { $0.name == normalized.interface }?.address
            if let error = VMNetworkPolicy.joinConfigurationError(normalized, bridgeAddress: bridgeAddress) {
                throw HelperError.io(error)
            }
            try storage.setSettingData(JSONEncoder().encode(Payload(version: 1, preferences: normalized)), forKey: Self.key)
            return
        case .nat:
            break
        }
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
    static let ownerKey = "OMARCHY_NETWORK_OWNER_PID"
    static let addressingKey = "OMARCHY_NETWORK_ADDRESSING"
    static let addressKey = "OMARCHY_NETWORK_ADDRESS"
    static let prefixKey = "OMARCHY_NETWORK_PREFIX"
    static let gatewayKey = "OMARCHY_NETWORK_GATEWAY"
    static let dnsKey = "OMARCHY_NETWORK_DNS"
    static let keys = [
        modeKey, interfaceKey, compatibilityKey, sshKey, ownerKey,
        addressingKey, addressKey, prefixKey, gatewayKey, dnsKey,
    ]

    static let joinInterfaceError = "The bridge name is not valid."
    static let joinPrefixError = "The prefix must be from 1 to 30."
    static let joinAddressFormatError = "Enter an IPv4 address."
    static let joinGatewayFormatError = "Enter an IPv4 gateway, or leave it blank."
    static let joinNetworkAddressError = "The address is the network address."
    static let joinBroadcastError = "The address is the broadcast address."
    static let joinGatewayIsAddressError = "The address is the gateway."
    static let joinBridgeAddressError = "That address belongs to this Mac on the bridge."
    static let joinGatewayOutsideError = "The gateway is outside the subnet."
    static let joinGatewayHostError = "The gateway is the network or broadcast address."
    static let joinDNSError = "DNS must be a list of IPv4 addresses."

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

    static func joinConfigurationError(_ preferences: VMNetworkPreferences, bridgeAddress: String?) -> String? {
        let interface = preferences.interface.trimmingCharacters(in: .whitespacesAndNewlines)
        guard validInterface(interface) else { return joinInterfaceError }
        guard preferences.addressing == .manual else { return nil }
        guard (1...30).contains(preferences.prefix) else { return joinPrefixError }
        let addressText = preferences.address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let address = ipv4(addressText) else { return joinAddressFormatError }
        let gatewayText = preferences.gateway.trimmingCharacters(in: .whitespacesAndNewlines)
        let gateway: UInt32?
        if gatewayText.isEmpty {
            gateway = nil
        } else {
            guard let parsed = ipv4(gatewayText) else { return joinGatewayFormatError }
            gateway = parsed
        }
        let mask = ipv4Mask(prefix: preferences.prefix)
        let network = address & mask
        let broadcast = network | ~mask
        if address == network { return joinNetworkAddressError }
        if address == broadcast { return joinBroadcastError }
        if let gateway, address == gateway { return joinGatewayIsAddressError }
        if let bridgeAddress {
            let host = bridgeAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            if let hostAddress = ipv4(host), address == hostAddress { return joinBridgeAddressError }
        }
        if let gateway {
            if gateway & mask != network { return joinGatewayOutsideError }
            if gateway == network || gateway == broadcast { return joinGatewayHostError }
        }
        if preferences.dns.contains(where: { ipv4($0) == nil }) { return joinDNSError }
        return nil
    }

    static func joinFieldError(interface: String, addressing: VMNetworkAddressing, address: String,
                               prefixText: String, gateway: String, dnsText: String, bridgeAddress: String?) -> String? {
        guard validInterface(interface.trimmingCharacters(in: .whitespacesAndNewlines)) else { return joinInterfaceError }
        guard addressing == .manual else { return nil }
        let trimmedPrefix = prefixText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let prefix = Int(trimmedPrefix), String(prefix) == trimmedPrefix else { return joinPrefixError }
        guard let dns = dnsList(dnsText) else {
            let draft = VMNetworkPreferences(mode: .join, interface: interface, addressing: .manual,
                                              address: address, prefix: prefix, gateway: gateway, dns: [])
            return joinConfigurationError(draft, bridgeAddress: bridgeAddress) ?? joinDNSError
        }
        let preferences = VMNetworkPreferences(mode: .join, interface: interface, addressing: .manual,
                                                address: address, prefix: prefix, gateway: gateway, dns: dns)
        return joinConfigurationError(preferences, bridgeAddress: bridgeAddress)
    }

    static func dnsList(_ text: String) -> [String]? {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        guard parts.allSatisfy({ ipv4($0) != nil }) else { return nil }
        return parts
    }

    static func ipv4(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard part.count <= 3, let octet = UInt32(part), octet <= 255, String(octet) == part else { return nil }
            value = (value << 8) | octet
        }
        return value
    }

    static func formatIPv4(_ value: UInt32) -> String {
        "\((value >> 24) & 255).\((value >> 16) & 255).\((value >> 8) & 255).\(value & 255)"
    }

    static func ipv4Mask(prefix: Int) -> UInt32 {
        if prefix <= 0 { return 0 }
        if prefix >= 32 { return UInt32.max }
        return UInt32.max << (32 - prefix)
    }

    static func ipv4PrefixLength(_ address: in_addr) -> Int {
        var bits = UInt32(bigEndian: address.s_addr)
        var count = 0
        while bits & 0x8000_0000 != 0 && count < 32 {
            count += 1
            bits &<<= 1
        }
        return count
    }

    static func subnetCIDR(address: String, prefix: Int) -> String? {
        guard (0...32).contains(prefix), let value = ipv4(address) else { return nil }
        let network = value & ipv4Mask(prefix: prefix)
        return "\(formatIPv4(network))/\(prefix)"
    }

    static func environment(base: [String: String], preferences: VMNetworkPreferences) -> [String: String] {
        var result = base
        for key in keys { result.removeValue(forKey: key) }
        result[modeKey] = preferences.mode.rawValue
        result[ownerKey] = String(ProcessInfo.processInfo.processIdentifier)
        switch preferences.mode {
        case .bridged:
            result[interfaceKey] = preferences.interface
            result[compatibilityKey] = preferences.wifiCompatibility ? "1" : "0"
            result[sshKey] = preferences.bridgedSSH ? "1" : "0"
            result.removeValue(forKey: PortForwardPolicy.environmentKey)
        case .join:
            result[interfaceKey] = preferences.interface
            result[compatibilityKey] = "0"
            result[sshKey] = preferences.bridgedSSH ? "1" : "0"
            result[addressingKey] = preferences.addressing.rawValue
            if preferences.addressing == .manual {
                result[addressKey] = preferences.address
                result[prefixKey] = String(preferences.prefix)
                let gateway = preferences.gateway.trimmingCharacters(in: .whitespacesAndNewlines)
                if !gateway.isEmpty {
                    result[gatewayKey] = gateway
                }
                if !preferences.dns.isEmpty {
                    result[dnsKey] = preferences.dns.joined(separator: ",")
                }
            }
            result.removeValue(forKey: PortForwardPolicy.environmentKey)
        case .nat:
            break
        }
        return result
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

struct VMHostBridge: Equatable {
    let name: String
    let title: String
    let localizedName: String?
    let cidr: String?
    let address: String?
    let prefix: Int?
    let isActive: Bool
}

enum VMHostBridges {
    static func available() -> [VMHostBridge] {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(first) }
        struct Draft {
            var isBridge = false
            var isUp = false
            var address: String?
            var prefix: Int?
        }
        var drafts: [String: Draft] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let entry = current.pointee
            cursor = entry.ifa_next
            let name = String(cString: entry.ifa_name)
            guard let addressPointer = entry.ifa_addr else { continue }
            switch Int32(addressPointer.pointee.sa_family) {
            case AF_LINK:
                // sockaddr_dl.sdl_type is IFT_ETHER for macOS bridges.
                guard isBridgeDevice(name) else { continue }
                var draft = drafts[name, default: Draft()]
                draft.isBridge = true
                if entry.ifa_flags & UInt32(IFF_UP) != 0 { draft.isUp = true }
                drafts[name] = draft
            case AF_INET:
                var draft = drafts[name, default: Draft()]
                if draft.address == nil {
                    var socketAddress = addressPointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &socketAddress.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                        draft.address = String(cString: buffer)
                        if let maskPointer = entry.ifa_netmask, Int32(maskPointer.pointee.sa_family) == AF_INET {
                            let mask = maskPointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                            draft.prefix = VMNetworkPolicy.ipv4PrefixLength(mask)
                        }
                    }
                }
                drafts[name] = draft
            default:
                break
            }
        }
        let hostInterfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        return drafts.compactMap { name, draft -> VMHostBridge? in
            guard draft.isBridge else { return nil }
            let localized = hostInterfaces.first { (SCNetworkInterfaceGetBSDName($0) as String?) == name }
                .flatMap { SCNetworkInterfaceGetLocalizedDisplayName($0) as String? }
            let cidr = draft.address.flatMap { address in
                draft.prefix.flatMap { VMNetworkPolicy.subnetCIDR(address: address, prefix: $0) }
            }
            return VMHostBridge(
                name: name,
                title: menuTitle(name: name, localizedName: localized, cidr: cidr, isActive: draft.isUp),
                localizedName: localized,
                cidr: cidr,
                address: draft.address,
                prefix: draft.prefix,
                isActive: draft.isUp
            )
        }.sorted { $0.name < $1.name }
    }

    /// Bridge drivers answer BRIDGE_GET_FLAGS for a zeroed member struct with
    /// ENOENT. The SIOCGDRVSPEC macro is not imported into Swift.
    private static func isBridgeDevice(_ name: String) -> Bool {
        guard name.utf8.count < Int(IFNAMSIZ) else { return false }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var probe = [UInt8](repeating: 0, count: 80)
        var request = ifdrv()
        let copied = withUnsafeMutablePointer(to: &request.ifd_name) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(IFNAMSIZ)) { bytes in
                strncpy(bytes, name, Int(IFNAMSIZ) - 1) != nil
            }
        }
        guard copied else { return false }
        request.ifd_cmd = 2
        request.ifd_len = probe.count
        var ioctlErrno: Int32 = 0
        let result = probe.withUnsafeMutableBytes { bytes -> Int32 in
            request.ifd_data = bytes.baseAddress
            let rc = ioctl(fd, 3_223_873_915, &request)
            ioctlErrno = errno
            return rc
        }
        return result == 0 || ioctlErrno == ENOENT
    }

    static func attaches(_ name: String) -> Bool {
        available().contains { $0.name == name && $0.isActive && $0.address != nil }
    }

    static func menuTitle(name: String, localizedName: String?, cidr: String?, isActive: Bool) -> String {
        let network = cidr ?? "No address"
        let trimmed = localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let named = (trimmed?.isEmpty == false && trimmed != name) ? trimmed : nil
        var title = named.map { "\($0) · \(network) · \(name)" } ?? "\(network) · \(name)"
        if !isActive { title += " · Inactive" }
        return title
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
