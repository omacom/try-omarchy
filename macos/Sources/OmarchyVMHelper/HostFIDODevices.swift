import Foundation
import IOKit.hid

enum FIDODeviceSelector: Equatable, Hashable, Codable {
    case registryID(UInt64)
    case serial(vendorId: Int, productId: Int, serial: String)
    case port(vendorId: Int, productId: Int, locationId: Int, serial: String? = nil)

    var wireValue: String {
        switch self {
        case .registryID(let id):
            return String(format: "0x%016llx", id)
        case .serial(let vendorId, let productId, let serial):
            let encoded = Data(serial.utf8).map { String(format: "%02x", $0) }.joined()
            return String(format: "vid=%04x,pid=%04x,serial=%@", vendorId, productId, encoded)
        case .port(let vendorId, let productId, let locationId, let serial):
            let base = String(format: "vid=%04x,pid=%04x,location=0x%08x", vendorId, productId, UInt32(truncatingIfNeeded: locationId))
            guard let serial else { return base }
            let encoded = Data(serial.utf8).map { String(format: "%02x", $0) }.joined()
            return "\(base),serial=\(encoded)"
        }
    }

    var isPersistable: Bool {
        switch self {
        case .registryID: false
        case .serial, .port: isValid
        }
    }

    var isValid: Bool {
        switch self {
        case .registryID(let id):
            return id != 0
        case .serial(let vendorId, let productId, let serial):
            return Self.validUSBID(vendorId) && Self.validUSBID(productId) && Self.validSerial(serial) != nil
        case .port(let vendorId, let productId, let locationId, let serial):
            let serialOK = serial.map { Self.validSerial($0) != nil } ?? true
            return Self.validUSBID(vendorId) && Self.validUSBID(productId) && Self.validLocation(locationId) && serialOK
        }
    }

    var vendorId: Int? {
        switch self {
        case .registryID: nil
        case .serial(let vendorId, _, _), .port(let vendorId, _, _, _): vendorId
        }
    }

    var productId: Int? {
        switch self {
        case .registryID: nil
        case .serial(_, let productId, _), .port(_, let productId, _, _): productId
        }
    }

    var locationId: Int? {
        switch self {
        case .port(_, _, let locationId, _): locationId
        case .registryID, .serial: nil
        }
    }

    var serialNumber: String? {
        switch self {
        case .serial(_, _, let serial): serial
        case .port(_, _, _, let serial): serial
        case .registryID: nil
        }
    }

    var isSerialSelector: Bool {
        if case .serial = self { return true }
        return false
    }

    func matches(_ device: FIDODeviceIdentity) -> Bool {
        switch self {
        case .registryID(let id):
            return device.registryID == id
        case .serial(let vendorId, let productId, let serial):
            return device.vendorId == vendorId
                && device.productId == productId
                && Self.validSerial(device.serialNumber) == serial
        case .port(let vendorId, let productId, let locationId, let serial):
            let deviceSerial = Self.validSerial(device.serialNumber)
            guard device.vendorId == vendorId,
                  device.productId == productId,
                  device.locationId == locationId else { return false }
            // When pinned without a serial, refuse a replacement key that carries a distinguishing serial.
            return deviceSerial == serial
        }
    }

    static func parse(_ raw: String) -> FIDODeviceSelector? {
        if raw.hasPrefix("0x") {
            guard (3...18).contains(raw.count),
                  raw.dropFirst(2).allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  let id = UInt64(raw.dropFirst(2), radix: 16), id != 0 else { return nil }
            return .registryID(id)
        }
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
        guard (3...4).contains(parts.count) else { return nil }
        var values: [String: String] = [:]
        for part in parts {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return nil }
            let key = String(pair[0])
            guard ["vid", "pid", "serial", "location"].contains(key), values[key] == nil else { return nil }
            values[key] = String(pair[1])
        }
        guard let vidText = values["vid"], let pidText = values["pid"],
              vidText.count == 4, pidText.count == 4,
              vidText.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              pidText.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let vendorId = Int(vidText, radix: 16),
              let productId = Int(pidText, radix: 16) else { return nil }
        var parsedSerial: String?
        if let serialHex = values["serial"] {
            guard let serial = decodeSerialHex(serialHex) else { return nil }
            parsedSerial = serial
        }
        if let locationText = values["location"] {
            guard locationText.hasPrefix("0x"), (3...10).contains(locationText.count),
                  locationText.dropFirst(2).allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  let value = UInt32(locationText.dropFirst(2), radix: 16) else { return nil }
            let locationId = Int(value)
            guard validLocation(locationId) else { return nil }
            return .port(vendorId: vendorId, productId: productId, locationId: locationId, serial: parsedSerial)
        }
        if let parsedSerial, values.count == 3 {
            return .serial(vendorId: vendorId, productId: productId, serial: parsedSerial)
        }
        return nil
    }

    private static func decodeSerialHex(_ serialHex: String) -> String? {
        guard (2...256).contains(serialHex.count), serialHex.count.isMultiple(of: 2),
              serialHex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(serialHex.count / 2)
        var index = serialHex.startIndex
        while index < serialHex.endIndex {
            let next = serialHex.index(index, offsetBy: 2)
            guard let byte = UInt8(serialHex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        guard let decoded = String(bytes: bytes, encoding: .utf8),
              let trimmed = validSerial(decoded),
              trimmed == decoded else { return nil }
        return trimmed
    }

    static func validUSBID(_ value: Int) -> Bool {
        (0...0xFFFF).contains(value)
    }

    static func validLocation(_ locationId: Int) -> Bool {
        guard (1...0xFFFF_FFFF).contains(locationId) else { return false }
        return FIDODeviceIdentity.decodeHostPort(locationId) != nil
    }

    private static let placeholderSerials: Set<String> = [
        "none", "n/a", "na", "unknown", "default", "serial", "null", "uninitialized", "placeholder",
    ]

    static func validSerial(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128 else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { return nil }
        let lowered = trimmed.lowercased()
        if placeholderSerials.contains(lowered) { return nil }
        if lowered.count == 1 || Set(lowered).count == 1 { return nil }
        return trimmed
    }
}

enum FIDODeviceMatchStatus: Equatable {
    case connected(FIDODeviceIdentity)
    case absent
    case ambiguous
    case unsupported

    var connectedDevice: FIDODeviceIdentity? {
        if case .connected(let device) = self { return device }
        return nil
    }
}

enum FIDODevicePolicy {
    static let environmentKey = "OMARCHY_QEMU_GPU_FIDO_DEVICE"

    static func registryID(_ selector: String) -> UInt64? {
        guard case .registryID(let id) = FIDODeviceSelector.parse(selector) else { return nil }
        return id
    }

    static func selector(_ raw: String) -> FIDODeviceSelector? {
        FIDODeviceSelector.parse(raw)
    }

    static func selected(registryID: UInt64, from devices: [FIDODeviceIdentity]) -> FIDODeviceIdentity? {
        selected(selector: .registryID(registryID), from: devices)
    }

    static func match(selector: FIDODeviceSelector, from devices: [FIDODeviceIdentity]) -> FIDODeviceMatchStatus {
        guard selector.isValid else { return .absent }
        let matches = devices.filter { selector.matches($0) }
        if matches.isEmpty { return .absent }
        if matches.count > 1 { return .ambiguous }
        return matches[0].isSupported ? .connected(matches[0]) : .unsupported
    }

    static func selected(selector: FIDODeviceSelector, from devices: [FIDODeviceIdentity]) -> FIDODeviceIdentity? {
        match(selector: selector, from: devices).connectedDevice
    }

    static func validateLaunch(selectorRaw: String, usbHostProperties: String = "") -> String? {
        guard let selector = FIDODeviceSelector.parse(selectorRaw) else {
            return "OMARCHY_QEMU_GPU_FIDO_DEVICE must be one ID or selector from --list-fido-devices"
        }
        if !usbHostProperties.isEmpty {
            if case .registryID = selector {
                return "choose FIDO forwarding or whole-device USB passthrough when using a raw FIDO registry ID"
            }
            if conflictsWithUSB(selector: selector, usbDevice: nil, usbEnvironmentOverride: usbHostProperties) {
                return "choose FIDO forwarding or whole-device USB passthrough for the same device"
            }
        }
        return nil
    }

    /// Evaluates conflict using QEMU's effective matching semantics (including
    /// wildcard 0 for vendorid/productid) so Swift and run-qemu-gpu.sh agree.
    static func conflictsWithUSB(
        selector: FIDODeviceSelector,
        usbDevice: USBDeviceIdentity?,
        usbEnvironmentOverride: String? = nil
    ) -> Bool {
        if let override = usbEnvironmentOverride, !override.isEmpty {
            return conflictsWithUSBProperties(selector: selector, properties: override)
        }
        guard let usbDevice else { return false }
        return conflictsWithUSBFilter(
            selector: selector,
            usbVendorId: usbDevice.vendorId,
            usbProductId: usbDevice.productId,
            usbHostBus: usbDevice.hostBus,
            usbHostPort: usbDevice.hostPort
        )
    }

    private static func conflictsWithUSBProperties(selector: FIDODeviceSelector, properties: String) -> Bool {
        let parts = properties.split(separator: ",", omittingEmptySubsequences: false)
        var vendorId: Int?
        var productId: Int?
        var hostBus: Int?
        var hostPort: String?
        var seen: Set<String> = []
        for part in parts {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return true }
            let key = String(pair[0])
            let value = String(pair[1])
            guard seen.insert(key).inserted else { return true }
            switch key {
            case "vendorid":
                guard let parsed = parseUSBUInt(value, max: 0xFFFF) else { return true }
                vendorId = parsed
            case "productid":
                guard let parsed = parseUSBUInt(value, max: 0xFFFF) else { return true }
                productId = parsed
            case "hostbus":
                guard let parsed = parseUSBUInt(value, max: 0xFF) else { return true }
                hostBus = parsed
            case "hostport":
                hostPort = value
            default:
                break
            }
        }
        return conflictsWithUSBFilter(
            selector: selector,
            usbVendorId: vendorId,
            usbProductId: productId,
            usbHostBus: hostBus,
            usbHostPort: hostPort
        )
    }

    private static func parseUSBUInt(_ raw: String, max: Int) -> Int? {
        if raw.hasPrefix("0x") || raw.hasPrefix("0X") {
            let digits = raw.dropFirst(2)
            guard !digits.isEmpty, digits.count <= 8,
                  digits.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  let value = Int(digits, radix: 16), (0...max).contains(value) else { return nil }
            return value
        }
        guard !raw.isEmpty, raw.count <= 10,
              raw.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(raw, radix: raw.hasPrefix("0") ? 8 : 10), (0...max).contains(value) else { return nil }
        return value
    }

    private static func conflictsWithUSBFilter(
        selector: FIDODeviceSelector,
        usbVendorId: Int?,
        usbProductId: Int?,
        usbHostBus: Int?,
        usbHostPort: String?
    ) -> Bool {
        switch selector {
        case .registryID:
            return true
        case .serial(let fidoVid, let fidoPid, _):
            // A serial-matched key can move between ports during the session, so
            // any USB filter that could match its VID/PID (including wildcards) conflicts.
            if let vid = usbVendorId, vid != 0, vid != fidoVid { return false }
            if let pid = usbProductId, pid != 0, pid != fidoPid { return false }
            return true
        case .port(let fidoVid, let fidoPid, let locationId, _):
            if let vid = usbVendorId, vid != 0, vid != fidoVid { return false }
            if let pid = usbProductId, pid != 0, pid != fidoPid { return false }
            let fidoBus = (locationId >> 24) & 0xFF
            let fidoPort = FIDODeviceIdentity.decodeHostPort(locationId)
            if let usbHostBus, usbHostBus != fidoBus { return false }
            if let usbHostPort, let fidoPort, usbHostPort != fidoPort { return false }
            return true
        }
    }

    static func supports(transport: String, usagePage: Int, usage: Int,
                         inputBytes: Int, outputBytes: Int, descriptor: Data) -> Bool {
        transport == "USB" && usagePage == 0xf1d0 && usage == 1
            && inputBytes == 64 && outputBytes == 64 && supportsDescriptor(descriptor)
    }

    static func supportsDescriptor(_ descriptor: Data) -> Bool {
        struct Globals {
            var page: UInt32 = 0
            var size: UInt32 = 0
            var count: UInt32 = 0
        }
        let bytes = Array(descriptor)
        guard !bytes.isEmpty, bytes.count <= 4096 else { return false }
        var globals = Globals()
        var stack: [Globals] = []
        var usage: UInt32?
        var depth = 0
        var collections = 0
        var inputBits = 0
        var outputBits = 0
        var offset = 0
        while offset < bytes.count {
            let prefix = bytes[offset]
            offset += 1
            guard prefix != 0xfe else { return false }
            let size = [0, 1, 2, 4][Int(prefix & 3)]
            guard offset + size <= bytes.count else { return false }
            let value = bytes[offset..<(offset + size)].enumerated().reduce(UInt32(0)) {
                $0 | (UInt32($1.element) << ($1.offset * 8))
            }
            offset += size
            let type = (prefix >> 2) & 3
            let tag = prefix >> 4
            if type == 1 {
                switch tag {
                case 0: globals.page = value
                case 7: globals.size = value
                case 8: return false
                case 9: globals.count = value
                case 10:
                    guard stack.count < 8 else { return false }
                    stack.append(globals)
                case 11:
                    guard let previous = stack.popLast() else { return false }
                    globals = previous
                default: break
                }
            } else if type == 2 {
                guard tag == 0 else { return false }
                usage = value
            } else if type == 0 {
                switch tag {
                case 10:
                    if depth == 0 {
                        guard value == 1, collections == 0,
                              globals.page == 0xf1d0, usage == 1 else { return false }
                        collections += 1
                    } else if value == 1 {
                        return false
                    }
                    depth += 1
                    guard depth <= 8 else { return false }
                case 12:
                    guard depth > 0 else { return false }
                    depth -= 1
                case 8, 9:
                    guard depth > 0, globals.page == 0xf1d0,
                          usage == (tag == 8 ? 0x20 : 0x21),
                          globals.size > 0, globals.size <= 32,
                          globals.count > 0, globals.count <= 512 else { return false }
                    let bits = Int(globals.size * globals.count)
                    if tag == 8 { inputBits += bits } else { outputBits += bits }
                    guard inputBits <= 512, outputBits <= 512 else { return false }
                default: return false
                }
                usage = nil
            } else {
                return false
            }
        }
        return depth == 0 && stack.isEmpty && collections == 1 && inputBits == 512 && outputBits == 512
    }
}

struct FIDODeviceIdentity: Equatable, Codable, Sendable {
    let registryID: UInt64
    let name: String
    let isSupported: Bool
    var vendorId: Int? = nil
    var productId: Int? = nil
    var serialNumber: String? = nil
    var locationId: Int? = nil

    var selector: String { String(format: "0x%016llx", registryID) }

    var identifierText: String? {
        guard let vendorId, let productId else { return nil }
        return String(format: "%04x:%04x", vendorId, productId)
    }

    var displayName: String {
        let base = name.isEmpty ? "USB FIDO key" : name
        guard let identifierText else { return base }
        return "\(base) · \(identifierText)"
    }

    var hostBus: Int? {
        locationId.map { ($0 >> 24) & 0xFF }
    }

    var hostPort: String? {
        locationId.flatMap(Self.decodeHostPort)
    }

    static func decodeHostPort(_ locationId: Int) -> String? {
        var ports: [Int] = []
        var sawTerminator = false
        for shift in stride(from: 20, through: 0, by: -4) {
            let port = (locationId >> shift) & 0xF
            if port == 0 {
                sawTerminator = true
            } else {
                if sawTerminator { return nil }
                ports.append(port)
            }
        }
        return ports.isEmpty ? nil : ports.map(String.init).joined(separator: ".")
    }

    func stableSelector(among devices: [FIDODeviceIdentity]) -> FIDODeviceSelector? {
        guard isSupported, let vendorId, let productId,
              FIDODeviceSelector.validUSBID(vendorId),
              FIDODeviceSelector.validUSBID(productId) else { return nil }
        let serial = FIDODeviceSelector.validSerial(serialNumber)
        if let serial {
            let sameSerial = devices.filter {
                $0.vendorId == vendorId && $0.productId == productId
                    && FIDODeviceSelector.validSerial($0.serialNumber) == serial
            }
            if sameSerial.count <= 1 {
                return .serial(vendorId: vendorId, productId: productId, serial: serial)
            }
        }
        if let locationId, FIDODeviceSelector.validLocation(locationId) {
            return .port(vendorId: vendorId, productId: productId, locationId: locationId, serial: serial)
        }
        return nil
    }

    func selectionName(among devices: [FIDODeviceIdentity]) -> String {
        guard let stable = stableSelector(among: devices) else { return displayName }
        return SavedSecurityKey(name: name, selector: stable).selectionName
    }
}

struct SavedSecurityKey: Equatable, Codable {
    var name: String
    var selector: FIDODeviceSelector

    var displayName: String {
        let base = name.isEmpty ? "USB FIDO key" : name
        if let vendorId = selector.vendorId, let productId = selector.productId {
            return "\(base) · \(String(format: "%04x:%04x", vendorId, productId))"
        }
        return base
    }

    var selectionName: String {
        switch selector {
        case .serial(_, _, let serial):
            return "\(displayName) · S/N \(serial)"
        case .port(_, _, let locationId, let serial):
            let bus = (locationId >> 24) & 0xFF
            let portPart = FIDODeviceIdentity.decodeHostPort(locationId).map { "bus \(bus), port \($0)" }
            let parts = [displayName, serial.map { "S/N \($0)" }, portPart].compactMap { $0 }
            return parts.joined(separator: " · ")
        case .registryID:
            return displayName
        }
    }

    var survivesAnyPort: Bool {
        selector.isSerialSelector
    }

    func matches(_ device: FIDODeviceIdentity) -> Bool {
        selector.matches(device)
    }

    init(name: String, selector: FIDODeviceSelector) {
        self.name = name
        self.selector = selector
    }

    init?(device: FIDODeviceIdentity, among devices: [FIDODeviceIdentity]) {
        guard let selector = device.stableSelector(among: devices) else { return nil }
        self.name = device.name
        self.selector = selector
    }
}

struct SecurityKeyPreference: Equatable {
    var key: SavedSecurityKey?
    var isEnabled: Bool
    var requiresReselection: Bool = false
    var selectionID: UUID?

    static let disabled = Self(key: nil, isEnabled: false, requiresReselection: false)

    var activeKey: SavedSecurityKey? {
        guard isEnabled, !requiresReselection, let key, key.selector.isPersistable else { return nil }
        return key
    }
}

private enum PendingKeyLockout {
    private static let defaults = UserDefaults(suiteName: "dev.tryomarchy.security-key-lockouts")

    static func contains(_ id: UUID?) -> Bool {
        guard let id else { return false }
        return defaults?.bool(forKey: id.uuidString) ?? true
    }

    static func record(_ id: UUID?) {
        guard let id else { return }
        defaults?.set(true, forKey: id.uuidString)
    }

    static func clear(_ id: UUID?) {
        guard let id, contains(id) else { return }
        defaults?.removeObject(forKey: id.uuidString)
    }
}

struct SecurityKeyPreferenceStore: @unchecked Sendable {
    static let key = "securityKeyPreferences"
    static let selectionEnvironmentKey = "OMARCHY_QEMU_GPU_FIDO_SELECTION_ID"
    static let schemaVersion = 1
    private static let mutationLock = NSLock()

    private let storage: any LauncherSettingsStorage

    init(storage: any LauncherSettingsStorage) {
        self.storage = storage
    }

    init(defaults: UserDefaults) {
        self.init(storage: defaults)
    }

    func load() -> SecurityKeyPreference {
        var preference = decode(storage.settingData(forKey: Self.key))
        if PendingKeyLockout.contains(preference.selectionID) {
            preference.requiresReselection = true
        }
        return preference
    }

    private func decode(_ data: Data?) -> SecurityKeyPreference {
        guard let data,
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.schemaVersion == Self.schemaVersion,
              let key = payload.key, key.selector.isPersistable else {
            return .disabled
        }
        return SecurityKeyPreference(
            key: key,
            isEnabled: payload.isEnabled,
            requiresReselection: payload.requiresReselection ?? false,
            selectionID: payload.selectionID
        )
    }

    func save(_ preference: SecurityKeyPreference) throws {
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        let data = try encode(preference, selectionID: preference.key?.selector.isSerialSelector == true ? UUID() : nil)
        var previous: UUID?
        do {
            try storage.updateSettingData(forKey: Self.key) { current in
                previous = decode(current).selectionID
                return data
            }
        } catch HelperError.io(let message) where message == "The settings file is unreadable." {
            try storage.setSettingData(data, forKey: Self.key)
        }
        PendingKeyLockout.clear(previous)
    }

    func setEnabled(_ enabled: Bool, expectedSelector: FIDODeviceSelector? = nil) throws {
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        try storage.updateSettingData(forKey: Self.key) { current in
            var preference = decode(current)
            guard let key = preference.key else { return nil }
            if let expectedSelector, key.selector != expectedSelector { return nil }
            if PendingKeyLockout.contains(preference.selectionID) {
                preference.requiresReselection = true
            }
            preference.isEnabled = enabled
            return try encode(preference, selectionID: preference.selectionID)
        }
    }

    private func encode(_ preference: SecurityKeyPreference, selectionID: UUID?) throws -> Data {
        let savedKey = preference.key.flatMap { $0.selector.isPersistable ? $0 : nil }
        let payload = Payload(
            schemaVersion: Self.schemaVersion,
            key: savedKey,
            isEnabled: preference.isEnabled && savedKey != nil,
            requiresReselection: preference.requiresReselection && savedKey != nil,
            selectionID: selectionID
        )
        return try JSONEncoder().encode(payload)
    }

    @discardableResult
    func recordAmbiguousIfMatching(_ selector: FIDODeviceSelector, selectionID: UUID?) -> Bool {
        guard selector.isSerialSelector else { return true }
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        do {
            var missing = false
            try storage.updateSettingData(forKey: Self.key) { current in
                guard let current else {
                    missing = true
                    return nil
                }
                var preference = decode(current)
                guard preference.key?.selector == selector, preference.selectionID == selectionID,
                      !preference.requiresReselection else { return nil }
                preference.requiresReselection = true
                return try encode(preference, selectionID: selectionID)
            }
            if missing {
                PendingKeyLockout.record(selectionID)
            }
            return !missing
        } catch {
            PendingKeyLockout.record(selectionID)
            fputs("[fido-bridge] Could not persist duplicate-serial lockout: \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    func loadAndRecordAmbiguity(connected: [FIDODeviceIdentity]) -> SecurityKeyPreference {
        var preference = load()
        guard let key = preference.key, key.selector.isSerialSelector else { return preference }
        let pending = PendingKeyLockout.contains(preference.selectionID)
        if pending || (!preference.requiresReselection && FIDODevicePolicy.match(selector: key.selector, from: connected) == .ambiguous) {
            preference.requiresReselection = true
            recordAmbiguousIfMatching(key.selector, selectionID: preference.selectionID)
        }
        return preference
    }

    private struct Payload: Codable {
        let schemaVersion: Int
        let key: SavedSecurityKey?
        let isEnabled: Bool
        let requiresReselection: Bool?
        let selectionID: UUID?
    }
}

struct SecurityKeyLaunchConfiguration: Equatable {
    let key: SavedSecurityKey?
    let environment: [String: String]

    static func make(
        baseEnvironment: [String: String],
        preference: SecurityKeyPreference,
        connected: [FIDODeviceIdentity] = [],
        usbDevice: USBDeviceIdentity? = nil
    ) -> Self {
        var environment = baseEnvironment
        environment.removeValue(forKey: SecurityKeyPreferenceStore.selectionEnvironmentKey)
        if let override = baseEnvironment[FIDODevicePolicy.environmentKey], !override.isEmpty {
            if let overrideSelector = FIDODeviceSelector.parse(override),
               overrideSelector.isSerialSelector,
               preference.key?.selector == overrideSelector,
               let selectionID = preference.selectionID {
                environment[SecurityKeyPreferenceStore.selectionEnvironmentKey] = selectionID.uuidString
            }
            return Self(key: nil, environment: environment)
        }
        environment.removeValue(forKey: FIDODevicePolicy.environmentKey)
        let usbOverride = baseEnvironment[USBPassthroughPolicy.environmentKey]
        guard let key = preference.activeKey,
              FIDODevicePolicy.match(selector: key.selector, from: connected) != .ambiguous,
              !FIDODevicePolicy.conflictsWithUSB(
                selector: key.selector,
                usbDevice: usbDevice,
                usbEnvironmentOverride: (usbOverride?.isEmpty == false) ? usbOverride : nil
              ) else {
            return Self(key: nil, environment: environment)
        }
        environment[FIDODevicePolicy.environmentKey] = key.selector.wireValue
        environment[SecurityKeyPreferenceStore.selectionEnvironmentKey] = preference.selectionID?.uuidString
        return Self(key: key, environment: environment)
    }
}

struct SecurityKeyMenuState: Equatable {
    let key: SavedSecurityKey?
    let isEnabled: Bool
    let requiresReselection: Bool
    let matchStatus: FIDODeviceMatchStatus
    let hasConflictWithUSB: Bool
    let environmentOverride: String?

    init(
        key: SavedSecurityKey?,
        isEnabled: Bool,
        requiresReselection: Bool = false,
        matchStatus: FIDODeviceMatchStatus,
        hasConflictWithUSB: Bool,
        environmentOverride: String?
    ) {
        self.key = key
        self.isEnabled = isEnabled
        self.requiresReselection = requiresReselection
        self.matchStatus = matchStatus
        self.hasConflictWithUSB = hasConflictWithUSB
        self.environmentOverride = environmentOverride
    }

    var isConnected: Bool {
        matchStatus.connectedDevice != nil
    }

    static let disabled = Self(
        key: nil, isEnabled: false, requiresReselection: false, matchStatus: .absent,
        hasConflictWithUSB: false, environmentOverride: nil
    )

    static func make(
        preference: SecurityKeyPreference,
        connected: [FIDODeviceIdentity],
        usbDevice: USBDeviceIdentity? = nil,
        environment: [String: String]
    ) -> Self {
        let override = environment[FIDODevicePolicy.environmentKey]
        let usbOverride = environment[USBPassthroughPolicy.environmentKey]
        let isEnabled = preference.isEnabled && preference.key != nil
        let status: FIDODeviceMatchStatus = preference.key.map {
            FIDODevicePolicy.match(selector: $0.selector, from: connected)
        } ?? .absent
        let requiresReselection = preference.requiresReselection
            || (preference.key?.selector.isSerialSelector == true && status == .ambiguous)
        let hasConflict = isEnabled && (preference.key.map {
            FIDODevicePolicy.conflictsWithUSB(
                selector: $0.selector,
                usbDevice: usbDevice,
                usbEnvironmentOverride: (usbOverride?.isEmpty == false) ? usbOverride : nil
            )
        } ?? false)
        return Self(
            key: preference.key,
            isEnabled: isEnabled,
            requiresReselection: requiresReselection,
            matchStatus: status,
            hasConflictWithUSB: hasConflict,
            environmentOverride: (override?.isEmpty == false) ? override : nil
        )
    }
}

final class SecurityKeySessionStore: @unchecked Sendable {
    private let lock = NSLock()
    private let persistent: SecurityKeyPreferenceStore
    private let isDisposable: Bool
    private var ephemeralPreference: SecurityKeyPreference = .disabled

    init(persistent: SecurityKeyPreferenceStore, isDisposable: Bool) {
        self.persistent = persistent
        self.isDisposable = isDisposable
    }

    deinit {
        PendingKeyLockout.clear(ephemeralPreference.selectionID)
    }

    func load() -> SecurityKeyPreference {
        guard isDisposable else { return persistent.load() }
        lock.lock()
        defer { lock.unlock() }
        if PendingKeyLockout.contains(ephemeralPreference.selectionID) {
            ephemeralPreference.requiresReselection = true
        }
        return ephemeralPreference
    }

    func loadAndRecordAmbiguity(connected: [FIDODeviceIdentity]) -> SecurityKeyPreference {
        if isDisposable {
            lock.lock()
            defer { lock.unlock() }
            if let key = ephemeralPreference.key,
               key.selector.isSerialSelector,
               !ephemeralPreference.requiresReselection,
               FIDODevicePolicy.match(selector: key.selector, from: connected) == .ambiguous {
                ephemeralPreference.requiresReselection = true
            }
            if PendingKeyLockout.contains(ephemeralPreference.selectionID) {
                ephemeralPreference.requiresReselection = true
            }
            return ephemeralPreference
        }
        return persistent.loadAndRecordAmbiguity(connected: connected)
    }

    func save(_ preference: SecurityKeyPreference) throws {
        if isDisposable {
            lock.lock()
            let previousID = ephemeralPreference.selectionID
            ephemeralPreference = preference
            ephemeralPreference.selectionID = preference.key?.selector.isSerialSelector == true ? UUID() : nil
            lock.unlock()
            PendingKeyLockout.clear(previousID)
        } else {
            try persistent.save(preference)
        }
    }

    func setEnabled(_ enabled: Bool, expectedSelector: FIDODeviceSelector? = nil) throws {
        if isDisposable {
            lock.lock()
            defer { lock.unlock() }
            guard let key = ephemeralPreference.key else { return }
            if let expectedSelector, key.selector != expectedSelector { return }
            if PendingKeyLockout.contains(ephemeralPreference.selectionID) {
                ephemeralPreference.requiresReselection = true
            }
            ephemeralPreference.isEnabled = enabled
        } else {
            try persistent.setEnabled(enabled, expectedSelector: expectedSelector)
        }
    }

    func reset() throws {
        try save(.disabled)
    }
}

enum FIDODeviceOpenError: Error, LocalizedError, Equatable {
    case absent
    case ambiguous
    case busy
    case hostSleeping
    case unsupported
    case io(String)

    var errorDescription: String? {
        switch self {
        case .absent:
            "the selected USB FIDO interface is not connected"
        case .ambiguous:
            "more than one connected USB FIDO interface matches the saved selection"
        case .busy:
            "the selected USB FIDO interface is currently in use on the Mac"
        case .hostSleeping:
            "the Mac is going to sleep"
        case .unsupported:
            "the selected USB FIDO interface has an unsupported report layout"
        case .io(let message):
            message
        }
    }
}

enum HostFIDODevices {
    static let matchingCriteria: [String: Any] = [
        kIOHIDDeviceUsagePageKey: 0xf1d0,
        kIOHIDDeviceUsageKey: 1,
        kIOHIDTransportKey: "USB",
    ]

    static func connected() -> [FIDODeviceIdentity] {
        devices().compactMap { identity($0) }.sorted {
            if $0.name != $1.name {
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            return $0.registryID < $1.registryID
        }
    }

    static func match(selector: FIDODeviceSelector) -> FIDODeviceMatchStatus {
        FIDODevicePolicy.match(selector: selector, from: connected())
    }

    static func open(registryID: UInt64, received: @escaping ([UInt8]) -> Void,
                     failed: @escaping () -> Void) throws -> FIDOReportDevice {
        try open(selector: .registryID(registryID), received: received, failed: failed)
    }

    static func open(selector: FIDODeviceSelector, expectedRegistryID: UInt64? = nil,
                     received: @escaping ([UInt8]) -> Void,
                     failed: @escaping () -> Void) throws -> FIDOReportDevice {
        let available = devices().compactMap { device in identity(device).map { (device, $0) } }
        let matches = available.filter { selector.matches($0.1) }
        if matches.isEmpty { throw FIDODeviceOpenError.absent }
        if matches.count > 1 { throw FIDODeviceOpenError.ambiguous }
        if let expectedRegistryID, matches[0].1.registryID != expectedRegistryID {
            throw FIDODeviceOpenError.absent
        }
        guard matches[0].1.isSupported else { throw FIDODeviceOpenError.unsupported }
        return try MacFIDODevice(device: matches[0].0, received: received, failed: failed)
    }

    private static func devices() -> [IOHIDDevice] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, matchingCriteria as CFDictionary)
        return (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>).map(Array.init) ?? []
    }

    static func identity(_ device: IOHIDDevice) -> FIDODeviceIdentity? {
        guard let id = registryID(of: device) else { return nil }
        func integer(_ key: String) -> Int? { (IOHIDDeviceGetProperty(device, key as CFString) as? NSNumber)?.intValue }
        func location(_ key: String) -> Int? { (IOHIDDeviceGetProperty(device, key as CFString) as? NSNumber).map { Int($0.uint32Value) } }
        let supported = FIDODevicePolicy.supports(
            transport: IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String ?? "",
            usagePage: integer(kIOHIDPrimaryUsagePageKey) ?? 0,
            usage: integer(kIOHIDPrimaryUsageKey) ?? 0,
            inputBytes: integer(kIOHIDMaxInputReportSizeKey) ?? 0,
            outputBytes: integer(kIOHIDMaxOutputReportSizeKey) ?? 0,
            descriptor: IOHIDDeviceGetProperty(device, kIOHIDReportDescriptorKey as CFString) as? Data ?? Data()
        )
        let serial = IOHIDDeviceGetProperty(device, kIOHIDSerialNumberKey as CFString) as? String
        return FIDODeviceIdentity(
            registryID: id,
            name: IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "USB FIDO key",
            isSupported: supported,
            vendorId: integer(kIOHIDVendorIDKey),
            productId: integer(kIOHIDProductIDKey),
            serialNumber: FIDODeviceSelector.validSerial(serial),
            locationId: location(kIOHIDLocationIDKey)
        )
    }

    static func registryID(of device: IOHIDDevice) -> UInt64? {
        var id: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &id) == KERN_SUCCESS,
              id != 0 else { return nil }
        return id
    }
}

enum HostFIDODeviceEvent: Equatable, Sendable {
    case attached(FIDODeviceIdentity)
    case removed(registryID: UInt64)
    case unknownChange
}

/// Tracks attached FIDO interfaces across ordered IOKit arrival and removal
/// callbacks so brief overlaps of two keys sharing a serial number are always
/// observed even if the first key is unplugged before a rescan runs.
final class HostFIDODeviceTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var liveByRegistryID: [UInt64: FIDODeviceIdentity] = [:]

    @discardableResult
    func apply(_ event: HostFIDODeviceEvent) -> [FIDODeviceIdentity] {
        lock.lock()
        defer { lock.unlock() }
        switch event {
        case .attached(let device):
            liveByRegistryID[device.registryID] = device
        case .removed(let registryID):
            liveByRegistryID.removeValue(forKey: registryID)
        case .unknownChange:
            break
        }
        return Array(liveByRegistryID.values)
    }
}

final class HostFIDODeviceWatcher: @unchecked Sendable {
    private final class Box: @unchecked Sendable {
        let manager: IOHIDManager
        let onEvent: @Sendable (HostFIDODeviceEvent) -> Void
        let lock = NSLock()
        var cancelled = false
        var knownRegistryIDs: [UnsafeRawPointer: UInt64] = [:]

        init(manager: IOHIDManager, onEvent: @escaping @Sendable (HostFIDODeviceEvent) -> Void) {
            self.manager = manager
            self.onEvent = onEvent
        }

        func handleMatched(_ device: IOHIDDevice) {
            let key = Unmanaged.passUnretained(device).toOpaque()
            let identity = HostFIDODevices.identity(device)
            lock.lock()
            let active = !cancelled
            if active, let identity {
                knownRegistryIDs[key] = identity.registryID
            }
            lock.unlock()
            guard active else { return }
            onEvent(identity.map { .attached($0) } ?? .unknownChange)
        }

        func handleRemoved(_ device: IOHIDDevice) {
            let key = Unmanaged.passUnretained(device).toOpaque()
            let queriedID = HostFIDODevices.registryID(of: device)
            lock.lock()
            let active = !cancelled
            let recordedID = knownRegistryIDs.removeValue(forKey: key)
            lock.unlock()
            guard active else { return }
            if let id = recordedID ?? queriedID {
                onEvent(.removed(registryID: id))
            } else {
                onEvent(.unknownChange)
            }
        }
    }

    private let queue = DispatchQueue(label: "dev.tryomarchy.native.fido-watcher")
    private let lock = NSLock()
    private var box: Box?

    static func handleLauncherEvent(
        _ event: HostFIDODeviceEvent,
        tracker: HostFIDODeviceTracker,
        recordTracked: ([FIDODeviceIdentity]) -> Void,
        onChange: () -> Void
    ) {
        let tracked = tracker.apply(event)
        recordTracked(tracked)
        onChange()
    }

    convenience init(
        recordTracked: @escaping @Sendable ([FIDODeviceIdentity]) -> Void,
        onChange: @escaping @Sendable () -> Void
    ) {
        let tracker = HostFIDODeviceTracker()
        self.init(onEvent: { event in
            Self.handleLauncherEvent(event, tracker: tracker, recordTracked: recordTracked, onChange: onChange)
        })
    }

    init(onEvent: @escaping @Sendable (HostFIDODeviceEvent) -> Void) {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let box = Box(manager: manager, onEvent: onEvent)
        self.box = box
        let retained = Unmanaged.passRetained(box)
        let context = retained.toOpaque()
        IOHIDManagerSetDeviceMatching(manager, HostFIDODevices.matchingCriteria as CFDictionary)
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            guard let context else { return }
            Unmanaged<Box>.fromOpaque(context).takeUnretainedValue().handleMatched(device)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            Unmanaged<Box>.fromOpaque(context).takeUnretainedValue().handleRemoved(device)
        }, context)
        IOHIDManagerSetDispatchQueue(manager, queue)
        IOHIDManagerSetCancelHandler(manager) {
            retained.release()
        }
        IOHIDManagerActivate(manager)
    }

    deinit {
        stop()
    }

    func stop() {
        lock.lock()
        let current = box
        box = nil
        lock.unlock()
        guard let current else { return }
        current.lock.lock()
        current.cancelled = true
        current.knownRegistryIDs.removeAll()
        current.lock.unlock()
        IOHIDManagerCancel(current.manager)
    }
}

private final class MacFIDODevice: FIDOReportDevice {
    private final class CallbackBox: @unchecked Sendable {
        let device: IOHIDDevice
        let buffer = NSMutableData(length: 64)!
        let received: ([UInt8]) -> Void
        let failed: () -> Void
        let lock = NSLock()
        var closed = false

        init(device: IOHIDDevice, received: @escaping ([UInt8]) -> Void, failed: @escaping () -> Void) {
            self.device = device
            self.received = received
            self.failed = failed
        }

        var isClosed: Bool {
            lock.lock()
            defer { lock.unlock() }
            return closed
        }
    }

    private let queue = DispatchQueue(label: "dev.tryomarchy.native.fido-device", qos: .userInitiated)
    private let lock = NSLock()
    private var box: CallbackBox?

    init(device: IOHIDDevice, received: @escaping ([UInt8]) -> Void, failed: @escaping () -> Void) throws {
        let status = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        guard status == kIOReturnSuccess else {
            switch status {
            case kIOReturnExclusiveAccess:
                throw FIDODeviceOpenError.busy
            case kIOReturnNoDevice, kIOReturnNotAttached:
                throw FIDODeviceOpenError.absent
            default:
                throw FIDODeviceOpenError.io("cannot take temporary ownership of the selected FIDO interface")
            }
        }
        let box = CallbackBox(device: device, received: received, failed: failed)
        self.box = box
        let retained = Unmanaged.passRetained(box)
        let context = retained.toOpaque()
        IOHIDDeviceRegisterInputReportCallback(
            device,
            box.buffer.mutableBytes.assumingMemoryBound(to: UInt8.self),
            64,
            { context, result, _, type, id, report, count in
                guard let context else { return }
                let owner = Unmanaged<CallbackBox>.fromOpaque(context).takeUnretainedValue()
                guard !owner.isClosed else { return }
                guard result == kIOReturnSuccess, type == kIOHIDReportTypeInput, id == 0, count == 64 else {
                    owner.failed()
                    return
                }
                owner.received(Array(UnsafeBufferPointer(start: report, count: 64)))
            },
            context
        )
        IOHIDDeviceRegisterRemovalCallback(device, { context, _, _ in
            guard let context else { return }
            let owner = Unmanaged<CallbackBox>.fromOpaque(context).takeUnretainedValue()
            guard !owner.isClosed else { return }
            owner.failed()
        }, context)
        IOHIDDeviceSetDispatchQueue(device, queue)
        IOHIDDeviceSetCancelHandler(device) {
            retained.release()
        }
        IOHIDDeviceActivate(device)
    }

    deinit {
        close()
    }

    func write(_ report: [UInt8]) throws {
        lock.lock()
        let current = box
        lock.unlock()
        guard let current, !current.isClosed, report.count == 64 else {
            throw FIDODeviceOpenError.absent
        }
        let result = report.withUnsafeBufferPointer {
            IOHIDDeviceSetReport(current.device, kIOHIDReportTypeOutput, 0, $0.baseAddress!, $0.count)
        }
        guard result == kIOReturnSuccess else {
            switch result {
            case kIOReturnNoDevice, kIOReturnNotAttached, kIOReturnAborted, kIOReturnNotResponding, kIOReturnNotOpen:
                throw FIDODeviceOpenError.absent
            case kIOReturnExclusiveAccess:
                throw FIDODeviceOpenError.busy
            default:
                throw FIDODeviceOpenError.io("cannot write the selected FIDO interface")
            }
        }
    }

    func close() {
        lock.lock()
        let current = box
        box = nil
        lock.unlock()
        guard let current else { return }
        current.lock.lock()
        current.closed = true
        current.lock.unlock()
        IOHIDDeviceClose(current.device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        IOHIDDeviceCancel(current.device)
    }
}
