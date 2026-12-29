import Foundation
import IOKit.hid

enum FIDODeviceSelector: Equatable, Hashable, Codable {
    case registryID(UInt64)
    case serial(vendorId: Int, productId: Int, serial: String)
    case port(vendorId: Int, productId: Int, locationId: Int)

    var wireValue: String {
        switch self {
        case .registryID(let id):
            return String(format: "0x%016llx", id)
        case .serial(let vendorId, let productId, let serial):
            let encoded = Data(serial.utf8).map { String(format: "%02x", $0) }.joined()
            return String(format: "vid=%04x,pid=%04x,serial=%@", vendorId, productId, encoded)
        case .port(let vendorId, let productId, let locationId):
            return String(format: "vid=%04x,pid=%04x,location=0x%08x", vendorId, productId, UInt32(truncatingIfNeeded: locationId))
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
        case .port(let vendorId, let productId, let locationId):
            return Self.validUSBID(vendorId) && Self.validUSBID(productId) && Self.validLocation(locationId)
        }
    }

    var vendorId: Int? {
        switch self {
        case .registryID: nil
        case .serial(let vendorId, _, _), .port(let vendorId, _, _): vendorId
        }
    }

    var productId: Int? {
        switch self {
        case .registryID: nil
        case .serial(_, let productId, _), .port(_, let productId, _): productId
        }
    }

    var locationId: Int? {
        switch self {
        case .port(_, _, let locationId): locationId
        case .registryID, .serial: nil
        }
    }

    var serialNumber: String? {
        switch self {
        case .serial(_, _, let serial): serial
        case .registryID, .port: nil
        }
    }

    func matches(_ device: FIDODeviceIdentity) -> Bool {
        switch self {
        case .registryID(let id):
            return device.registryID == id
        case .serial(let vendorId, let productId, let serial):
            return device.vendorId == vendorId
                && device.productId == productId
                && Self.validSerial(device.serialNumber) == serial
        case .port(let vendorId, let productId, let locationId):
            return device.vendorId == vendorId
                && device.productId == productId
                && device.locationId == locationId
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
        guard parts.count == 3 else { return nil }
        var values: [String: String] = [:]
        for part in parts {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return nil }
            let key = String(pair[0])
            guard values[key] == nil else { return nil }
            values[key] = String(pair[1])
        }
        guard let vidText = values["vid"], let pidText = values["pid"],
              vidText.count == 4, pidText.count == 4,
              vidText.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              pidText.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let vendorId = Int(vidText, radix: 16),
              let productId = Int(pidText, radix: 16) else { return nil }
        if let serialHex = values["serial"], values.count == 3 {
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
                  let serial = validSerial(decoded) else { return nil }
            return .serial(vendorId: vendorId, productId: productId, serial: serial)
        }
        if let locationText = values["location"], values.count == 3 {
            guard locationText.hasPrefix("0x"), (3...10).contains(locationText.count),
                  locationText.dropFirst(2).allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  let value = UInt32(locationText.dropFirst(2), radix: 16) else { return nil }
            let locationId = Int(value)
            guard validLocation(locationId) else { return nil }
            return .port(vendorId: vendorId, productId: productId, locationId: locationId)
        }
        return nil
    }

    static func validUSBID(_ value: Int) -> Bool {
        (0...0xFFFF).contains(value)
    }

    static func validLocation(_ locationId: Int) -> Bool {
        guard (1...0xFFFF_FFFF).contains(locationId) else { return false }
        return FIDODeviceIdentity.decodeHostPort(locationId) != nil
    }

    static func validSerial(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128 else { return nil }
        guard !trimmed.allSatisfy({ $0 == "0" }) else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { return nil }
        return trimmed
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

    static func selected(selector: FIDODeviceSelector, from devices: [FIDODeviceIdentity]) -> FIDODeviceIdentity? {
        guard selector.isValid else { return nil }
        let matches = devices.filter { selector.matches($0) }
        guard matches.count == 1, matches[0].isSupported else { return nil }
        return matches[0]
    }

    static func conflictsWithUSB(
        selector: FIDODeviceSelector,
        connectedFIDO: [FIDODeviceIdentity],
        usbDevice: USBDeviceIdentity?
    ) -> Bool {
        guard let usbDevice else { return false }
        if let matched = selected(selector: selector, from: connectedFIDO) {
            if let fidoLocation = matched.locationId, let usbLocation = usbDevice.locationId {
                return fidoLocation == usbLocation
            }
            if let vid = matched.vendorId, let pid = matched.productId {
                return vid == usbDevice.vendorId && pid == usbDevice.productId
            }
            return true
        }
        switch selector {
        case .registryID:
            return true
        case .port(let vid, let pid, let locationId):
            if let usbLocation = usbDevice.locationId {
                return locationId == usbLocation
            }
            return vid == usbDevice.vendorId && pid == usbDevice.productId
        case .serial(let vid, let pid, _):
            return vid == usbDevice.vendorId && pid == usbDevice.productId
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

struct FIDODeviceIdentity: Equatable, Codable {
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
        for shift in stride(from: 20, through: 0, by: -4) {
            let port = (locationId >> shift) & 0xF
            guard port != 0 else { break }
            ports.append(port)
        }
        return ports.isEmpty ? nil : ports.map(String.init).joined(separator: ".")
    }

    func stableSelector(among devices: [FIDODeviceIdentity]) -> FIDODeviceSelector? {
        guard isSupported, let vendorId, let productId,
              FIDODeviceSelector.validUSBID(vendorId),
              FIDODeviceSelector.validUSBID(productId) else { return nil }
        if let serial = FIDODeviceSelector.validSerial(serialNumber) {
            let sameSerial = devices.filter {
                $0.vendorId == vendorId && $0.productId == productId
                    && FIDODeviceSelector.validSerial($0.serialNumber) == serial
            }
            if sameSerial.count <= 1 {
                return .serial(vendorId: vendorId, productId: productId, serial: serial)
            }
        }
        if let locationId, FIDODeviceSelector.validLocation(locationId) {
            return .port(vendorId: vendorId, productId: productId, locationId: locationId)
        }
        return nil
    }

    func selectionName(among devices: [FIDODeviceIdentity]) -> String {
        if let serial = FIDODeviceSelector.validSerial(serialNumber),
           stableSelector(among: devices).map({ if case .serial = $0 { return true }; return false }) == true {
            return "\(displayName) · S/N \(serial)"
        }
        if let bus = hostBus, let port = hostPort {
            return "\(displayName) · bus \(bus), port \(port)"
        }
        return displayName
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
        case .port(_, _, let locationId):
            let bus = (locationId >> 24) & 0xFF
            if let port = FIDODeviceIdentity.decodeHostPort(locationId) {
                return "\(displayName) · bus \(bus), port \(port)"
            }
            return displayName
        case .registryID:
            return displayName
        }
    }

    var survivesAnyPort: Bool {
        if case .serial = selector { return true }
        return false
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

    static let disabled = Self(key: nil, isEnabled: false)

    var activeKey: SavedSecurityKey? {
        guard isEnabled, let key, key.selector.isPersistable else { return nil }
        return key
    }
}

struct SecurityKeyPreferenceStore {
    static let key = "securityKeyPreferences"
    static let schemaVersion = 1

    private let storage: any LauncherSettingsStorage

    init(storage: any LauncherSettingsStorage) {
        self.storage = storage
    }

    init(defaults: UserDefaults) {
        self.init(storage: defaults)
    }

    func load() -> SecurityKeyPreference {
        guard let data = storage.settingData(forKey: Self.key),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.schemaVersion == Self.schemaVersion,
              let key = payload.key, key.selector.isPersistable else {
            return .disabled
        }
        return SecurityKeyPreference(key: key, isEnabled: payload.isEnabled)
    }

    func save(_ preference: SecurityKeyPreference) throws {
        let savedKey = preference.key.flatMap { $0.selector.isPersistable ? $0 : nil }
        let payload = Payload(
            schemaVersion: Self.schemaVersion,
            key: savedKey,
            isEnabled: preference.isEnabled && savedKey != nil
        )
        let data = try JSONEncoder().encode(payload)
        try storage.setSettingData(data, forKey: Self.key)
    }

    private struct Payload: Codable {
        let schemaVersion: Int
        let key: SavedSecurityKey?
        let isEnabled: Bool
    }
}

struct SecurityKeyLaunchConfiguration: Equatable {
    let key: SavedSecurityKey?
    let environment: [String: String]

    static func make(
        baseEnvironment: [String: String],
        preference: SecurityKeyPreference,
        connected: [FIDODeviceIdentity],
        usbDevice: USBDeviceIdentity? = nil
    ) -> Self {
        if let override = baseEnvironment[FIDODevicePolicy.environmentKey], !override.isEmpty {
            return Self(key: nil, environment: baseEnvironment)
        }
        var environment = baseEnvironment
        environment.removeValue(forKey: FIDODevicePolicy.environmentKey)
        guard let key = preference.activeKey,
              !FIDODevicePolicy.conflictsWithUSB(
                selector: key.selector, connectedFIDO: connected, usbDevice: usbDevice
              ) else {
            return Self(key: nil, environment: environment)
        }
        environment[FIDODevicePolicy.environmentKey] = key.selector.wireValue
        return Self(key: key, environment: environment)
    }
}

struct SecurityKeyMenuState: Equatable {
    let key: SavedSecurityKey?
    let isEnabled: Bool
    let isConnected: Bool
    let hasConflictWithUSB: Bool
    let environmentOverride: String?

    static let disabled = Self(
        key: nil, isEnabled: false, isConnected: false, hasConflictWithUSB: false, environmentOverride: nil
    )

    static func make(
        preference: SecurityKeyPreference,
        connected: [FIDODeviceIdentity],
        usbDevice: USBDeviceIdentity? = nil,
        environment: [String: String]
    ) -> Self {
        let override = environment[FIDODevicePolicy.environmentKey]
        let isEnabled = preference.isEnabled && preference.key != nil
        let isConnected = preference.key.map {
            FIDODevicePolicy.selected(selector: $0.selector, from: connected) != nil
        } ?? false
        let hasConflict = isEnabled && (preference.key.map {
            FIDODevicePolicy.conflictsWithUSB(
                selector: $0.selector, connectedFIDO: connected, usbDevice: usbDevice
            )
        } ?? false)
        return Self(
            key: preference.key,
            isEnabled: isEnabled,
            isConnected: isConnected,
            hasConflictWithUSB: hasConflict,
            environmentOverride: (override?.isEmpty == false) ? override : nil
        )
    }
}

enum FIDODeviceOpenError: Error, LocalizedError, Equatable {
    case absent
    case busy
    case unsupported
    case io(String)

    var errorDescription: String? {
        switch self {
        case .absent:
            "the selected USB FIDO interface is not connected"
        case .busy:
            "the selected USB FIDO interface is currently in use on the Mac"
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

    static func isPresent(selector: FIDODeviceSelector) -> Bool {
        FIDODevicePolicy.selected(selector: selector, from: connected()) != nil
    }

    static func open(registryID: UInt64, received: @escaping ([UInt8]) -> Void,
                     failed: @escaping () -> Void) throws -> FIDOReportDevice {
        try open(selector: .registryID(registryID), received: received, failed: failed)
    }

    static func open(selector: FIDODeviceSelector, received: @escaping ([UInt8]) -> Void,
                     failed: @escaping () -> Void) throws -> FIDOReportDevice {
        let available = devices().compactMap { device in identity(device).map { (device, $0) } }
        let matches = available.filter { selector.matches($0.1) }
        guard matches.count == 1 else {
            throw FIDODeviceOpenError.absent
        }
        guard matches[0].1.isSupported else {
            throw FIDODeviceOpenError.unsupported
        }
        return try MacFIDODevice(device: matches[0].0, received: received, failed: failed)
    }

    private static func devices() -> [IOHIDDevice] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, matchingCriteria as CFDictionary)
        return (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>).map(Array.init) ?? []
    }

    private static func identity(_ device: IOHIDDevice) -> FIDODeviceIdentity? {
        var id: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &id) == KERN_SUCCESS,
              id != 0 else { return nil }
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
}

final class HostFIDODeviceWatcher: @unchecked Sendable {
    private final class Box: @unchecked Sendable {
        let manager: IOHIDManager
        let onChange: @Sendable () -> Void
        let lock = NSLock()
        var cancelled = false

        init(manager: IOHIDManager, onChange: @escaping @Sendable () -> Void) {
            self.manager = manager
            self.onChange = onChange
        }

        func notify() {
            lock.lock()
            let active = !cancelled
            lock.unlock()
            if active { onChange() }
        }
    }

    private let queue = DispatchQueue(label: "dev.tryomarchy.native.fido-watcher")
    private let lock = NSLock()
    private var box: Box?

    init(onChange: @escaping @Sendable () -> Void) {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let box = Box(manager: manager, onChange: onChange)
        self.box = box
        let retained = Unmanaged.passRetained(box)
        let context = retained.toOpaque()
        IOHIDManagerSetDeviceMatching(manager, HostFIDODevices.matchingCriteria as CFDictionary)
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, _ in
            guard let context else { return }
            Unmanaged<Box>.fromOpaque(context).takeUnretainedValue().notify()
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, _ in
            guard let context else { return }
            Unmanaged<Box>.fromOpaque(context).takeUnretainedValue().notify()
        }, context)
        IOHIDManagerSetDispatchQueue(manager, queue)
        IOHIDManagerSetCancelHandler(manager) {
            // Balance passRetained only after IOHIDManager drains every pending callback.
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
            throw FIDODeviceOpenError.io("FIDO interface is closed")
        }
        let result = report.withUnsafeBufferPointer {
            IOHIDDeviceSetReport(current.device, kIOHIDReportTypeOutput, 0, $0.baseAddress!, $0.count)
        }
        guard result == kIOReturnSuccess else {
            throw FIDODeviceOpenError.io("cannot write the selected FIDO interface")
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
