import Darwin
import DiskArbitration
import Foundation
import IOKit
import IOKit.hid

struct USBDeviceIdentity: Equatable, Hashable, Codable {
    var vendorId: Int
    var productId: Int
    var name: String
    /// IOKit's `locationID`: controller in top byte, then one port nibble per tier.
    var locationId: Int? = nil
    var serialNumber: String? = nil
    /// True when this saved selection explicitly requires the device to have no
    /// valid serial (newly saved serial-less device). Legacy pre-upgrade records
    /// omit this field and decode as `false`, so they still match by port.
    var expectsNoSerial: Bool = false
    /// Non-persisted runtime attributes used for picker safety and guidance.
    var deviceClass: Int? = nil
    var isBuiltIn: Bool = false
    var isNonRemovable: Bool = false
    var hasFIDOInterface: Bool = false
    var hasMassStorage: Bool = false
    var isBlockedVMDisk: Bool = false
    var isBlockedBootDisk: Bool = false
    var isBlockedLookupFailure: Bool = false

    private enum CodingKeys: String, CodingKey {
        case vendorId, productId, name, locationId, serialNumber, expectsNoSerial
    }

    init(
        vendorId: Int,
        productId: Int,
        name: String,
        locationId: Int? = nil,
        serialNumber: String? = nil,
        expectsNoSerial: Bool = false,
        deviceClass: Int? = nil,
        isBuiltIn: Bool = false,
        isNonRemovable: Bool = false,
        hasFIDOInterface: Bool = false,
        hasMassStorage: Bool = false,
        isBlockedVMDisk: Bool = false,
        isBlockedBootDisk: Bool = false,
        isBlockedLookupFailure: Bool = false
    ) {
        self.vendorId = vendorId
        self.productId = productId
        self.name = name
        self.locationId = locationId
        self.serialNumber = Self.validSerial(serialNumber)
        self.expectsNoSerial = self.serialNumber == nil ? expectsNoSerial : false
        self.deviceClass = deviceClass
        self.isBuiltIn = isBuiltIn
        self.isNonRemovable = isNonRemovable
        self.hasFIDOInterface = hasFIDOInterface
        self.hasMassStorage = hasMassStorage
        self.isBlockedVMDisk = isBlockedVMDisk
        self.isBlockedBootDisk = isBlockedBootDisk
        self.isBlockedLookupFailure = isBlockedLookupFailure
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        vendorId = try container.decode(Int.self, forKey: .vendorId)
        productId = try container.decode(Int.self, forKey: .productId)
        name = try container.decode(String.self, forKey: .name)
        locationId = try container.decodeIfPresent(Int.self, forKey: .locationId)
        serialNumber = Self.validSerial(try container.decodeIfPresent(String.self, forKey: .serialNumber))
        let decodedNoSerial = try container.decodeIfPresent(Bool.self, forKey: .expectsNoSerial) ?? false
        expectsNoSerial = serialNumber == nil ? decodedNoSerial : false
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.vendorId == rhs.vendorId
            && lhs.productId == rhs.productId
            && lhs.name == rhs.name
            && lhs.locationId == rhs.locationId
            && lhs.serialNumber == rhs.serialNumber
            && lhs.expectsNoSerial == rhs.expectsNoSerial
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(vendorId)
        hasher.combine(productId)
        hasher.combine(name)
        hasher.combine(locationId)
        hasher.combine(serialNumber)
        hasher.combine(expectsNoSerial)
    }

    var identifierText: String {
        String(format: "%04x:%04x", vendorId, productId)
    }

    var displayName: String {
        name.isEmpty ? identifierText : "\(name) · \(identifierText)"
    }

    var hostBus: Int? {
        locationId.map { ($0 >> 24) & 0xFF }
    }

    var hostPort: String? {
        guard let locationId else { return nil }
        return Self.decodeHostPort(locationId)
    }

    static func decodeHostPort(_ locationId: Int) -> String? {
        guard (1...0xFFFF_FFFF).contains(locationId) else { return nil }
        var ports: [Int] = []
        var sawZero = false
        for shift in stride(from: 20, through: 0, by: -4) {
            let port = (locationId >> shift) & 0xF
            if port == 0 {
                sawZero = true
            } else {
                guard !sawZero else { return nil }
                ports.append(port)
            }
        }
        return ports.isEmpty ? nil : ports.map(String.init).joined(separator: ".")
    }

    var hasValidSerial: Bool {
        Self.validSerial(serialNumber) != nil
    }

    var isSafeToShare: Bool {
        USBSafetyPolicy.blockReason(for: self) == nil
    }

    var blockReason: String? {
        USBSafetyPolicy.blockReason(for: self)
    }

    func matches(_ other: USBDeviceIdentity) -> Bool {
        vendorId == other.vendorId && productId == other.productId
    }

    /// Strict physical match for live connected devices in the picker:
    /// requires exact VID, PID, port location, and valid serial equality
    /// (never falls back to legacy port-only matching).
    func matchesExactPhysicalDevice(_ other: USBDeviceIdentity) -> Bool {
        matches(other)
            && locationId == other.locationId
            && Self.validSerial(serialNumber) == Self.validSerial(other.serialNumber)
    }

    /// Returns true when this connected device satisfies a saved selection (`saved`).
    /// Serial-only selections follow across ports; port-pinned selections with a
    /// serial require both the same port and exact serial; newly saved serial-less
    /// selections (`saved.expectsNoSerial`) require the same port and no valid serial;
    /// legacy pre-upgrade port-only records (no `serialNumber`, `expectsNoSerial == false`)
    /// match by exact VID/PID/location so existing saved devices keep working.
    func matchesSavedSelection(_ saved: USBDeviceIdentity) -> Bool {
        guard matches(saved) else { return false }
        let connectedSerial = Self.validSerial(serialNumber)
        let savedSerial = Self.validSerial(saved.serialNumber)
        if let savedSerial, saved.locationId == nil {
            return connectedSerial == savedSerial
        }
        guard locationId == saved.locationId else { return false }
        if let savedSerial {
            return connectedSerial == savedSerial
        }
        if saved.expectsNoSerial {
            return connectedSerial == nil
        }
        // Legacy pre-upgrade port-only saved record without serial metadata.
        return saved.locationId != nil
    }

    /// Builds the saved identity to persist when the user chooses this device.
    /// Uses serial matching (any USB port) when this device has a unique valid
    /// serial among currently connected devices; falls back to port pinning otherwise.
    func savedSelection(among connected: [USBDeviceIdentity]) -> USBDeviceIdentity {
        if let serial = Self.validSerial(serialNumber) {
            let duplicates = connected.filter {
                $0.vendorId == vendorId && $0.productId == productId && Self.validSerial($0.serialNumber) == serial
            }
            if duplicates.count <= 1 {
                return USBDeviceIdentity(
                    vendorId: vendorId,
                    productId: productId,
                    name: name,
                    locationId: nil,
                    serialNumber: serial
                )
            }
            return USBDeviceIdentity(
                vendorId: vendorId,
                productId: productId,
                name: name,
                locationId: locationId,
                serialNumber: serial
            )
        }
        return USBDeviceIdentity(
            vendorId: vendorId,
            productId: productId,
            name: name,
            locationId: locationId,
            serialNumber: nil,
            expectsNoSerial: true
        )
    }

    var survivesAnyPort: Bool {
        hasValidSerial && locationId == nil
    }

    var selectionName: String {
        if let serial = Self.validSerial(serialNumber) {
            if let bus = hostBus, let port = hostPort {
                return "\(displayName) · S/N \(serial) · bus \(bus), port \(port)"
            }
            return "\(displayName) · S/N \(serial)"
        }
        guard let bus = hostBus, let port = hostPort else { return displayName }
        return "\(displayName) · bus \(bus), port \(port)"
    }

    private static let placeholderSerials: Set<String> = [
        "none", "n/a", "na", "unknown", "default", "serial", "null", "uninitialized", "placeholder",
    ]

    private static func isASCIISpace(_ scalar: UnicodeScalar) -> Bool {
        scalar.value == 0x20 || (scalar.value >= 0x09 && scalar.value <= 0x0D)
    }

    private static func asciiLower(_ scalar: UnicodeScalar) -> UInt32 {
        (scalar.value >= 0x41 && scalar.value <= 0x5A) ? (scalar.value + 32) : scalar.value
    }

    /// Matches `usb_valid_serial_string` in `macos/usb-helper/usb-safety.h`
    /// identically so Swift and C never disagree on non-ASCII or whitespace strings.
    static func validSerial(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var scalars = Substring.UnicodeScalarView(raw.unicodeScalars)
        while let first = scalars.first, isASCIISpace(first) { scalars.removeFirst() }
        while let last = scalars.last, isASCIISpace(last) { scalars.removeLast() }
        let trimmed = String(scalars)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128 else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { return nil }
        let folded = trimmed.unicodeScalars.map(asciiLower)
        if folded.count <= 1 || Set(folded).count <= 1 { return nil }
        if trimmed.unicodeScalars.allSatisfy({ $0.value < 0x80 }) {
            let lowered = String(String.UnicodeScalarView(folded.compactMap { UnicodeScalar($0) }))
            if placeholderSerials.contains(lowered) { return nil }
        }
        return trimmed
    }
}

enum USBBackingLookupResult: Equatable {
    case resolved(Set<Int>)
    case failed
}

enum USBSafetyPolicy {
    static let hubDeviceClass = 9

    static func blockReason(for device: USBDeviceIdentity) -> String? {
        if device.deviceClass == hubDeviceClass {
            return "USB hubs cannot be shared with Omarchy."
        }
        if device.isBuiltIn {
            return "Built-in Mac devices cannot be shared with Omarchy."
        }
        if device.isNonRemovable {
            return "Non-removable Mac devices cannot be shared with Omarchy."
        }
        if device.isBlockedLookupFailure {
            return "Could not verify protected Mac or VM disks — cannot be shared."
        }
        if device.isBlockedBootDisk {
            return "Contains macOS — cannot be shared."
        }
        if device.isBlockedVMDisk {
            return "Contains this VM — cannot be shared."
        }
        return nil
    }

    static func backingUSBLocations(forPath path: String) -> USBBackingLookupResult {
        guard !path.isEmpty else { return .failed }
        let lookupPath = existingStatfsTarget(forPath: path)
        guard let lookupPath else { return .failed }
        var fs = statfs()
        guard statfs(lookupPath, &fs) == 0 else { return .failed }
        let mntFrom = withUnsafePointer(to: fs.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard mntFrom.hasPrefix("/dev/") else { return .resolved([]) }
        let bsdName = String(mntFrom.dropFirst(5))
        guard !bsdName.isEmpty,
              let session = DASessionCreate(kCFAllocatorDefault) else { return .failed }
        var disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName)
        if disk == nil,
           let lastS = bsdName.lastIndex(of: "s"),
           lastS > bsdName.index(bsdName.startIndex, offsetBy: min(4, bsdName.count)),
           bsdName[bsdName.index(after: lastS)...].allSatisfy(\.isNumber) {
            disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, String(bsdName[..<lastS]))
        }
        guard let disk else { return .failed }
        let media = DADiskCopyIOMedia(disk)
        guard media != IO_OBJECT_NULL else { return .failed }
        defer { IOObjectRelease(media) }
        return ancestorUSBLocations(of: media)
    }

    /// Resolves a planned workspace path (such as `VM/v1` before first launch)
    /// to its nearest existing ancestor directory when `statfs` returns `ENOENT`,
    /// while refusing to cross `/` or `/Volumes` so unmounted external volumes
    /// and bogus paths still fail closed.
    private static func existingStatfsTarget(forPath path: String) -> String? {
        var fs = statfs()
        if statfs(path, &fs) == 0 { return path }
        guard errno == ENOENT else { return nil }
        var current = URL(fileURLWithPath: path).standardizedFileURL
        while true {
            let parent = current.deletingLastPathComponent().standardizedFileURL
            let parentPath = parent.path
            if parentPath == current.path || parentPath == "/" || parentPath.caseInsensitiveCompare("/Volumes") == .orderedSame {
                return nil
            }
            if statfs(parentPath, &fs) == 0 {
                return parentPath
            }
            guard errno == ENOENT else { return nil }
            current = parent
        }
    }

    /// Walks all parents in `kIOServicePlane` (BFS) so multi-store APFS
    /// containers identify every backing USB disk; fails closed on traversal error.
    private static func ancestorUSBLocations(of entry: io_registry_entry_t) -> USBBackingLookupResult {
        let rootEntry = IORegistryGetRootEntry(kIOMainPortDefault)
        guard rootEntry != IO_OBJECT_NULL else { return .failed }
        defer { IOObjectRelease(rootEntry) }
        var queue: [(io_registry_entry_t, Int)] = []
        var visited: Set<UInt64> = []
        var locations: Set<Int> = []
        IOObjectRetain(entry)
        queue.append((entry, 0))
        var startID: UInt64 = 0
        if IORegistryEntryGetRegistryEntryID(entry, &startID) == KERN_SUCCESS {
            visited.insert(startID)
        }
        var index = 0
        var ok = true
        while index < queue.count, ok {
            let (current, depth) = queue[index]
            index += 1
            if IOObjectConformsTo(current, "IOUSBHostDevice") != 0 {
                if let prop = IORegistryEntryCreateCFProperty(current, "locationID" as CFString, kCFAllocatorDefault, 0),
                   let number = prop.takeRetainedValue() as? NSNumber,
                   number.uint32Value > 0 {
                    locations.insert(Int(number.uint32Value))
                } else {
                    ok = false
                }
                IOObjectRelease(current)
                continue
            }
            if IOObjectIsEqualTo(current, rootEntry) != 0 {
                IOObjectRelease(current)
                continue
            }
            guard depth < 64 else {
                IOObjectRelease(current)
                ok = false
                break
            }
            var parents: io_iterator_t = IO_OBJECT_NULL
            let kr = IORegistryEntryGetParentIterator(current, kIOServicePlane, &parents)
            IOObjectRelease(current)
            guard kr == KERN_SUCCESS, parents != IO_OBJECT_NULL else {
                ok = false
                break
            }
            var sawParent = false
            while case let parent = IOIteratorNext(parents), parent != IO_OBJECT_NULL {
                sawParent = true
                var pid: UInt64 = 0
                if IORegistryEntryGetRegistryEntryID(parent, &pid) == KERN_SUCCESS {
                    if !visited.insert(pid).inserted {
                        IOObjectRelease(parent)
                        continue
                    }
                }
                if queue.count < 256 {
                    queue.append((parent, depth + 1))
                } else {
                    IOObjectRelease(parent)
                    ok = false
                    break
                }
            }
            if IOIteratorIsValid(parents) == 0 || !sawParent {
                ok = false
            }
            IOObjectRelease(parents)
        }
        while index < queue.count {
            IOObjectRelease(queue[index].0)
            index += 1
        }
        return ok ? .resolved(locations) : .failed
    }
}

enum USBDeviceMatchStatus: Equatable {
    case connected(USBDeviceIdentity)
    case absent
    case ambiguous
    case blocked(String)
    case unsafeLocation

    var connectedDevice: USBDeviceIdentity? {
        if case .connected(let device) = self { return device }
        return nil
    }
}

struct USBDevicePreference: Equatable {
    var device: USBDeviceIdentity?
    var isEnabled: Bool
    var requiresReselection: Bool = false
    /// Minted whenever the user explicitly chooses a device in the picker.
    /// Preserved across Off/On toggles so toggling cannot clear an ambiguity
    /// lockout and stale bridge observations cannot lock a newer selection.
    var selectionId: String? = nil

    static let disabled = Self(device: nil, isEnabled: false, requiresReselection: false, selectionId: nil)

    var activeDevice: USBDeviceIdentity? {
        guard isEnabled, !requiresReselection, let device else { return nil }
        return device
    }
}

struct USBDevicePreferenceStore {
    static let key = "usbDevicePreferences"
    static let schemaVersion = 1

    private let storage: any LauncherSettingsStorage

    init(storage: any LauncherSettingsStorage) {
        self.storage = storage
    }

    init(defaults: UserDefaults) {
        self.init(storage: defaults)
    }

    func load() -> USBDevicePreference {
        guard let data = storage.settingData(forKey: Self.key),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.schemaVersion == Self.schemaVersion,
              let device = payload.device, USBPassthroughPolicy.isValid(device) else {
            return .disabled
        }
        return USBDevicePreference(
            device: device,
            isEnabled: payload.isEnabled,
            requiresReselection: payload.requiresReselection ?? false,
            selectionId: payload.selectionId
        )
    }

    func save(_ preference: USBDevicePreference) throws {
        let validDevice = preference.device.flatMap { USBPassthroughPolicy.isValid($0) ? $0 : nil }
        let payload = Payload(
            schemaVersion: Self.schemaVersion,
            device: validDevice,
            isEnabled: preference.isEnabled && validDevice != nil,
            requiresReselection: preference.requiresReselection && validDevice != nil,
            selectionId: validDevice != nil ? preference.selectionId : nil
        )
        let data = try JSONEncoder().encode(payload)
        try storage.setSettingData(data, forKey: Self.key)
    }

    func loadAndRecordAmbiguity(connected: [USBDeviceIdentity]) -> USBDevicePreference {
        var preference = load()
        if let device = preference.device,
           device.survivesAnyPort,
           !preference.requiresReselection,
           USBPassthroughPolicy.match(device, from: connected) == .ambiguous,
           let selector = USBPassthroughPolicy.wireSelector(for: device) {
            preference.requiresReselection = true
            _ = try? recordAmbiguousIfMatching(selector: selector, selectionId: preference.selectionId)
        }
        return preference
    }

    /// Atomically marks `requiresReselection = true` inside the settings lock
    /// only if the stored preference still targets the exact `(selector, selectionId)`,
    /// preventing stale observations from locking a newer user selection.
    @discardableResult
    func recordAmbiguousIfMatching(selector: String, selectionId: String? = nil) throws -> Bool {
        var matched = false
        try storage.updateSettingData(forKey: Self.key) { existingData in
            guard let existingData,
                  let payload = try? JSONDecoder().decode(Payload.self, from: existingData),
                  payload.schemaVersion == Self.schemaVersion,
                  let device = payload.device,
                  device.survivesAnyPort,
                  USBPassthroughPolicy.wireSelector(for: device) == selector else {
                return nil
            }
            if payload.selectionId != selectionId {
                return nil
            }
            matched = true
            if payload.requiresReselection == true { return nil }
            let updated = Payload(
                schemaVersion: Self.schemaVersion,
                device: device,
                isEnabled: payload.isEnabled,
                requiresReselection: true,
                selectionId: payload.selectionId
            )
            return try? JSONEncoder().encode(updated)
        }
        return matched
    }

    private struct Payload: Codable {
        let schemaVersion: Int
        let device: USBDeviceIdentity?
        let isEnabled: Bool
        let requiresReselection: Bool?
        let selectionId: String?
    }
}

final class USBDeviceSessionStore {
    private let persistent: USBDevicePreferenceStore
    private let isDisposable: Bool
    private var ephemeralPreference: USBDevicePreference = .disabled

    init(persistent: USBDevicePreferenceStore, isDisposable: Bool) {
        self.persistent = persistent
        self.isDisposable = isDisposable
    }

    func load() -> USBDevicePreference {
        isDisposable ? ephemeralPreference : persistent.load()
    }

    func loadAndRecordAmbiguity(connected: [USBDeviceIdentity]) -> USBDevicePreference {
        if isDisposable {
            if let device = ephemeralPreference.device,
               device.survivesAnyPort,
               !ephemeralPreference.requiresReselection,
               USBPassthroughPolicy.match(device, from: connected) == .ambiguous {
                ephemeralPreference.requiresReselection = true
            }
            return ephemeralPreference
        }
        return persistent.loadAndRecordAmbiguity(connected: connected)
    }

    /// Syncs a runtime bridge ambiguity marker into the session store so a
    /// disposable VM retains its lockout even if the duplicate unplugged while
    /// Settings was closed or before an in-app VM restart.
    func syncRuntimeAmbiguity(_ marker: USBAmbiguityMarker) {
        if isDisposable {
            if let device = ephemeralPreference.device,
               device.survivesAnyPort,
               USBPassthroughPolicy.wireSelector(for: device) == marker.selector,
               ephemeralPreference.selectionId == marker.selectionId {
                ephemeralPreference.requiresReselection = true
            }
        } else {
            _ = try? persistent.recordAmbiguousIfMatching(
                selector: marker.selector,
                selectionId: marker.selectionId
            )
        }
    }

    func save(_ preference: USBDevicePreference) throws {
        if isDisposable {
            ephemeralPreference = preference
        } else {
            try persistent.save(preference)
        }
    }

    func reset() throws {
        ephemeralPreference = .disabled
        try persistent.save(.disabled)
    }
}

enum USBDeviceEnumerationResult: Equatable {
    case devices([USBDeviceIdentity])
    case failed
}

enum HostUSBDevices {
    static let hubDeviceClass = USBSafetyPolicy.hubDeviceClass

    static func connected(vmStoragePath: String? = nil) -> [USBDeviceIdentity] {
        switch enumerate(vmStoragePath: vmStoragePath) {
        case .devices(let list): return list
        case .failed: return []
        }
    }

    static func enumerate(vmStoragePath: String? = nil) -> USBDeviceEnumerationResult {
        let bootLookup = USBSafetyPolicy.backingUSBLocations(forPath: "/")
        let vmLookup: USBBackingLookupResult = vmStoragePath.flatMap { !$0.isEmpty ? $0 : nil }
            .map { USBSafetyPolicy.backingUSBLocations(forPath: $0) } ?? .resolved([])
        let lookupFailed: Bool
        let bootLocations: Set<Int>
        let vmLocations: Set<Int>
        switch (bootLookup, vmLookup) {
        case (.resolved(let boot), .resolved(let vm)):
            lookupFailed = false
            bootLocations = boot
            vmLocations = vm
        default:
            lookupFailed = true
            bootLocations = []
            vmLocations = []
        }
        let fidoLocations = connectedFIDOLocations()
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { return .failed }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return .failed
        }
        defer { IOObjectRelease(iterator) }

        var devices: [USBDeviceIdentity] = []
        var enumerationFailed = false
        for attempt in 0..<3 {
            devices.removeAll(keepingCapacity: true)
            enumerationFailed = false
            while case let service = IOIteratorNext(iterator), service != 0 {
                defer { IOObjectRelease(service) }
                var unmanaged: Unmanaged<CFMutableDictionary>?
                guard IORegistryEntryCreateCFProperties(service, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                      let properties = unmanaged?.takeRetainedValue() as? [String: Any] else {
                    enumerationFailed = true
                    continue
                }
                guard let vendorId = (properties["idVendor"] as? NSNumber)?.intValue,
                      let productId = (properties["idProduct"] as? NSNumber)?.intValue else {
                    continue
                }
                let deviceClass = (properties["bDeviceClass"] as? NSNumber)?.intValue
                if deviceClass == hubDeviceClass { continue }
                let isBuiltIn = isTruthy(properties["Built-In"]) || isTruthy(properties["BuiltIn"])
                let isNonRemovable = isTruthy(properties["non-removable"]) || isTruthy(properties["NonRemovable"])
                if isBuiltIn || isNonRemovable { continue }

                let locationId = (properties["locationID"] as? NSNumber).map { Int($0.uint32Value) }
                let name = (properties["USB Product Name"] as? String)
                    ?? (properties["kUSBProductString"] as? String)
                    ?? ""
                let serial = (properties["USB Serial Number"] as? String)
                    ?? (properties["kUSBSerialNumberString"] as? String)
                let hasStorage = deviceClass == 8 || hasMassStorageDescendant(service)
                let device = USBDeviceIdentity(
                    vendorId: vendorId,
                    productId: productId,
                    name: name,
                    locationId: locationId,
                    serialNumber: serial,
                    deviceClass: deviceClass,
                    isBuiltIn: isBuiltIn,
                    isNonRemovable: isNonRemovable,
                    hasFIDOInterface: locationId.map { fidoLocations.contains($0) } ?? false,
                    hasMassStorage: hasStorage,
                    isBlockedVMDisk: locationId.map { vmLocations.contains($0) } ?? false,
                    isBlockedBootDisk: locationId.map { bootLocations.contains($0) } ?? false,
                    isBlockedLookupFailure: lookupFailed
                )
                guard USBPassthroughPolicy.isValid(device) else { continue }
                devices.append(device)
            }
            if IOIteratorIsValid(iterator) != 0 { break }
            if attempt == 2 {
                enumerationFailed = true
            } else {
                IOIteratorReset(iterator)
            }
        }
        guard !enumerationFailed else { return .failed }
        devices.sort {
            if $0.name != $1.name {
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            if $0.identifierText != $1.identifierText {
                return $0.identifierText < $1.identifierText
            }
            return ($0.locationId ?? 0) < ($1.locationId ?? 0)
        }
        return .devices(devices)
    }

    private static func hasMassStorageDescendant(_ deviceService: io_registry_entry_t) -> Bool {
        var queue: [(io_registry_entry_t, Int)] = []
        var visited: Set<UInt64> = []
        IOObjectRetain(deviceService)
        queue.append((deviceService, 0))
        var startID: UInt64 = 0
        if IORegistryEntryGetRegistryEntryID(deviceService, &startID) == KERN_SUCCESS {
            visited.insert(startID)
        }
        var found = false
        var inspectionFailed = false
        var index = 0
        while index < queue.count, !found, !inspectionFailed {
            let (current, depth) = queue[index]
            index += 1
            if depth > 0 {
                if IOObjectConformsTo(current, "IOMedia") != 0
                    || IOObjectConformsTo(current, "IOStorage") != 0
                    || IOObjectConformsTo(current, "IOUSBMassStorageInterfaceNub") != 0 {
                    found = true
                    IOObjectRelease(current)
                    break
                }
                if IOObjectConformsTo(current, "IOUSBHostInterface") != 0 {
                    if let prop = IORegistryEntryCreateCFProperty(current, "bInterfaceClass" as CFString, kCFAllocatorDefault, 0),
                       let number = prop.takeRetainedValue() as? NSNumber {
                        if number.intValue == 8 {
                            found = true
                            IOObjectRelease(current)
                            break
                        }
                    } else {
                        inspectionFailed = true
                        IOObjectRelease(current)
                        break
                    }
                }
            }
            var children: io_iterator_t = IO_OBJECT_NULL
            let kr = IORegistryEntryGetChildIterator(current, kIOServicePlane, &children)
            IOObjectRelease(current)
            guard kr == KERN_SUCCESS, children != IO_OBJECT_NULL else {
                inspectionFailed = true
                break
            }
            var batch: [io_registry_entry_t] = []
            var iteratorValid = false
            for attempt in 0..<3 {
                for entry in batch { IOObjectRelease(entry) }
                batch.removeAll(keepingCapacity: true)
                while case let child = IOIteratorNext(children), child != IO_OBJECT_NULL {
                    batch.append(child)
                }
                if IOIteratorIsValid(children) != 0 {
                    iteratorValid = true
                    break
                }
                if attempt < 2 { IOIteratorReset(children) }
            }
            IOObjectRelease(children)
            if !iteratorValid {
                for entry in batch { IOObjectRelease(entry) }
                inspectionFailed = true
                break
            }
            if depth >= 6 && !batch.isEmpty {
                for entry in batch { IOObjectRelease(entry) }
                inspectionFailed = true
                break
            }
            for child in batch {
                var cid: UInt64 = 0
                if IORegistryEntryGetRegistryEntryID(child, &cid) == KERN_SUCCESS {
                    if !visited.insert(cid).inserted {
                        IOObjectRelease(child)
                        continue
                    }
                }
                if queue.count < 128 {
                    queue.append((child, depth + 1))
                } else {
                    IOObjectRelease(child)
                    inspectionFailed = true
                }
            }
        }
        while index < queue.count {
            IOObjectRelease(queue[index].0)
            index += 1
        }
        // Fail safe: if IOKit child inspection was incomplete or invalidated,
        // treat as potential storage so guest eject is required.
        return found || inspectionFailed
    }

    private static func isTruthy(_ value: Any?) -> Bool {
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.intValue != 0 }
        if let string = value as? String { return string.caseInsensitiveCompare("yes") == .orderedSame }
        return false
    }

    private static func connectedFIDOLocations() -> Set<Int> {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let criteria: [String: Any] = [
            kIOHIDDeviceUsagePageKey: 0xf1d0,
            kIOHIDDeviceUsageKey: 1,
            kIOHIDTransportKey: "USB",
        ]
        IOHIDManagerSetDeviceMatching(manager, criteria as CFDictionary)
        let hidDevices = (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>) ?? []
        var locations: Set<Int> = []
        for device in hidDevices {
            if let number = IOHIDDeviceGetProperty(device, kIOHIDLocationIDKey as CFString) as? NSNumber {
                locations.insert(Int(number.uint32Value))
            }
        }
        return locations
    }
}

final class HostUSBDeviceWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.tryomarchy.native.usb-watcher")
    private let onChange: @Sendable () -> Void
    private var notificationPort: IONotificationPortRef?
    private var addedIterator: io_iterator_t = 0
    private var removedIterator: io_iterator_t = 0
    private let lock = NSLock()
    private var stopped = false

    init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        notificationPort = port
        IONotificationPortSetDispatchQueue(port, queue)
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = { refcon, iterator in
            var found = false
            while case let service = IOIteratorNext(iterator), service != 0 {
                IOObjectRelease(service)
                found = true
            }
            guard found, let refcon else { return }
            let watcher = Unmanaged<HostUSBDeviceWatcher>.fromOpaque(refcon).takeUnretainedValue()
            watcher.notify()
        }
        if let matchAdded = IOServiceMatching("IOUSBHostDevice") {
            if IOServiceAddMatchingNotification(port, kIOMatchedNotification, matchAdded, callback, context, &addedIterator) == KERN_SUCCESS {
                while case let service = IOIteratorNext(addedIterator), service != 0 { IOObjectRelease(service) }
            }
        }
        if let matchRemoved = IOServiceMatching("IOUSBHostDevice") {
            if IOServiceAddMatchingNotification(port, kIOTerminatedNotification, matchRemoved, callback, context, &removedIterator) == KERN_SUCCESS {
                while case let service = IOIteratorNext(removedIterator), service != 0 { IOObjectRelease(service) }
            }
        }
    }

    deinit {
        stop()
    }

    private func notify() {
        lock.lock()
        let active = !stopped
        lock.unlock()
        if active { onChange() }
    }

    func stop() {
        queue.sync {
            lock.lock()
            guard !stopped else { lock.unlock(); return }
            stopped = true
            lock.unlock()
            if addedIterator != 0 { IOObjectRelease(addedIterator); addedIterator = 0 }
            if removedIterator != 0 { IOObjectRelease(removedIterator); removedIterator = 0 }
            if let port = notificationPort {
                IONotificationPortDestroy(port)
                notificationPort = nil
            }
        }
    }
}

enum USBPassthroughPolicy {
    /// Legacy QEMU `usb-host` developer override.
    static let environmentKey = "OMARCHY_QEMU_GPU_USB_HOST"
    /// Out-of-process `usb-redir` device selector used by the launcher and live bridge.
    static let deviceEnvironmentKey = "OMARCHY_QEMU_GPU_USB_DEVICE"
    /// Explicit picker selection token for boot-time duplicate-serial lockout matching.
    static let selectionIdEnvironmentKey = "OMARCHY_QEMU_GPU_USB_SELECTION_ID"

    static func isValid(_ device: USBDeviceIdentity) -> Bool {
        (0...0xFFFF).contains(device.vendorId) && (0...0xFFFF).contains(device.productId)
    }

    static func hasSafeSelector(_ device: USBDeviceIdentity) -> Bool {
        guard isValid(device) else { return false }
        if device.survivesAnyPort { return true }
        return device.locationId.flatMap { USBDeviceIdentity.decodeHostPort($0) } != nil
    }

    /// Legacy `usb-host` filter string for compatibility with explicit developer overrides.
    static func properties(for device: USBDeviceIdentity) -> String? {
        guard isValid(device), let location = device.locationId,
              (1...0xFFFF_FFFF).contains(location),
              let bus = device.hostBus, let port = device.hostPort else { return nil }
        let pair = String(format: "vendorid=0x%04x,productid=0x%04x", device.vendorId, device.productId)
        return "\(pair),hostbus=\(bus),hostport=\(port)"
    }

    static func wireSelector(for device: USBDeviceIdentity) -> String? {
        guard hasSafeSelector(device) else { return nil }
        if device.survivesAnyPort, let serial = USBDeviceIdentity.validSerial(device.serialNumber) {
            let hex = Data(serial.utf8).map { String(format: "%02x", $0) }.joined()
            return String(format: "vid=%04x,pid=%04x,serial=%@", device.vendorId, device.productId, hex)
        }
        guard let location = device.locationId else { return nil }
        let base = String(format: "vid=%04x,pid=%04x,location=0x%08x",
                          device.vendorId, device.productId, UInt32(truncatingIfNeeded: location))
        if let serial = USBDeviceIdentity.validSerial(device.serialNumber) {
            let hex = Data(serial.utf8).map { String(format: "%02x", $0) }.joined()
            return "\(base),serial=\(hex)"
        }
        return device.expectsNoSerial ? "\(base),serial=none" : base
    }

    static func parseWireSelector(_ raw: String) -> USBDeviceIdentity? {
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
        var expectsNoSerial = false
        if let serialHex = values["serial"] {
            if serialHex == "none" {
                expectsNoSerial = true
            } else {
                guard (2...256).contains(serialHex.count), serialHex.count.isMultiple(of: 2),
                      serialHex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
                var bytes: [UInt8] = []
                var idx = serialHex.startIndex
                while idx < serialHex.endIndex {
                    let next = serialHex.index(idx, offsetBy: 2)
                    guard let byte = UInt8(serialHex[idx..<next], radix: 16) else { return nil }
                    bytes.append(byte)
                    idx = next
                }
                guard let decoded = String(bytes: bytes, encoding: .utf8),
                      let trimmed = USBDeviceIdentity.validSerial(decoded),
                      trimmed == decoded else { return nil }
                parsedSerial = trimmed
            }
        }
        if let locationText = values["location"] {
            guard locationText.hasPrefix("0x"), (3...10).contains(locationText.count),
                  locationText.dropFirst(2).allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  let rawLoc = UInt32(locationText.dropFirst(2), radix: 16),
                  USBDeviceIdentity.decodeHostPort(Int(rawLoc)) != nil else { return nil }
            return USBDeviceIdentity(
                vendorId: vendorId,
                productId: productId,
                name: "",
                locationId: Int(rawLoc),
                serialNumber: parsedSerial,
                expectsNoSerial: expectsNoSerial
            )
        }
        guard let parsedSerial, !expectsNoSerial, values.count == 3 else { return nil }
        return USBDeviceIdentity(
            vendorId: vendorId,
            productId: productId,
            name: "",
            locationId: nil,
            serialNumber: parsedSerial
        )
    }

    static func match(_ saved: USBDeviceIdentity, from connected: [USBDeviceIdentity]) -> USBDeviceMatchStatus {
        guard hasSafeSelector(saved) else { return .unsafeLocation }
        let matches = connected.filter { $0.matchesSavedSelection(saved) }
        if matches.isEmpty { return .absent }
        if matches.count > 1 { return .ambiguous }
        if let reason = matches[0].blockReason { return .blocked(reason) }
        return .connected(matches[0])
    }
}

struct USBPassthroughLaunchConfiguration: Equatable {
    let device: USBDeviceIdentity?
    let environment: [String: String]

    static func make(
        baseEnvironment: [String: String],
        preference: USBDevicePreference,
        connected: [USBDeviceIdentity]
    ) -> Self {
        if let override = baseEnvironment[USBPassthroughPolicy.environmentKey], !override.isEmpty {
            return Self(device: nil, environment: baseEnvironment)
        }
        if let override = baseEnvironment[USBPassthroughPolicy.deviceEnvironmentKey], !override.isEmpty {
            return Self(device: nil, environment: baseEnvironment)
        }
        var environment = baseEnvironment
        environment.removeValue(forKey: USBPassthroughPolicy.environmentKey)
        environment.removeValue(forKey: USBPassthroughPolicy.deviceEnvironmentKey)
        environment.removeValue(forKey: USBPassthroughPolicy.selectionIdEnvironmentKey)
        // Explicit FIDO forwarding takes precedence so a saved (even unplugged)
        // USB device never blocks a FIDO launch.
        if let fido = baseEnvironment[FIDODevicePolicy.environmentKey], !fido.isEmpty {
            return Self(device: nil, environment: environment)
        }
        guard let device = preference.activeDevice,
              USBPassthroughPolicy.hasSafeSelector(device),
              USBPassthroughPolicy.match(device, from: connected) != .ambiguous,
              let selector = USBPassthroughPolicy.wireSelector(for: device) else {
            return Self(device: nil, environment: environment)
        }
        // Only reject when a connected match is explicitly blocked; an absent device
        // stays authorized so the live bridge attaches it automatically when plugged in.
        if case .blocked = USBPassthroughPolicy.match(device, from: connected) {
            return Self(device: nil, environment: environment)
        }
        environment[USBPassthroughPolicy.deviceEnvironmentKey] = selector
        if let selectionId = preference.selectionId, !selectionId.isEmpty {
            environment[USBPassthroughPolicy.selectionIdEnvironmentKey] = selectionId
        }
        return Self(device: device, environment: environment)
    }
}

struct USBLiveStatus: Equatable, Codable {
    enum State: String, Codable {
        case idle
        case waitingForDevice
        case connecting
        case attached
        case needsHelper
        case volumeBusy
        case guestBusy
        case blocked
        case ambiguous
        case busy
        case error
    }

    let state: State
    let detail: String?
    let deviceName: String?

    static let idle = Self(state: .idle, detail: nil, deviceName: nil)
}

struct USBAmbiguityMarker: Equatable, Codable {
    let selector: String
    let selectionId: String?
    let generation: UInt64
}

struct USBControlPayload: Equatable, Codable {
    var selector: String?
    var selectionId: String?
    var name: String?
    var isEnabled: Bool
    var generation: UInt64

    static let disabled = Self(selector: nil, selectionId: nil, name: nil, isEnabled: false, generation: 0)

    static func isBridgeActive(in socketDirectory: URL) -> Bool {
        let url = socketDirectory.appendingPathComponent("usb-control.json")
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && info.st_uid == getuid()
    }

    static func publish(preference: USBDevicePreference, in socketDirectory: URL) throws {
        let url = socketDirectory.appendingPathComponent("usb-control.json")
        let previous = USBPrivateJSONFile.read(Self.self, from: url)?.generation ?? 0
        let active = preference.activeDevice
        let payload = Self(
            selector: active.flatMap { USBPassthroughPolicy.wireSelector(for: $0) },
            selectionId: active != nil ? preference.selectionId : nil,
            name: active?.displayName,
            isEnabled: active != nil,
            generation: previous &+ 1
        )
        try USBPrivateJSONFile.write(payload, to: url)
    }
}

enum USBPrivateJSONFile {
    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try JSONEncoder().encode(value)
        let dir = url.deletingLastPathComponent()
        let temp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HelperError.io("Could not create \(url.lastPathComponent)") }
        let ok: Bool = data.withUnsafeBytes { raw in
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + written, raw.count - written)
                if n > 0 { written += n }
                else if n < 0 && errno == EINTR { continue }
                else { return false }
            }
            return true
        }
        let saved = ok && fchmod(fd, 0o600) == 0
        Darwin.close(fd)
        guard saved, rename(temp.path, url.path) == 0 else {
            unlink(temp.path)
            throw HelperError.io("Could not save \(url.lastPathComponent)")
        }
    }

    static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              info.st_size <= 65_536,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

struct USBDeviceMenuState: Equatable {
    let device: USBDeviceIdentity?
    let isEnabled: Bool
    let requiresReselection: Bool
    let selectionId: String?
    let matchStatus: USBDeviceMatchStatus
    let liveStatus: USBLiveStatus?
    let environmentOverride: String?
    let overrideKey: String?

    var isConnected: Bool {
        matchStatus.connectedDevice != nil
    }

    var hasUnsafeLocation: Bool {
        if case .unsafeLocation = matchStatus { return true }
        return device.map { !USBPassthroughPolicy.hasSafeSelector($0) } ?? false
    }

    static let disabled = Self(
        device: nil,
        isEnabled: false,
        requiresReselection: false,
        selectionId: nil,
        matchStatus: .absent,
        liveStatus: nil,
        environmentOverride: nil,
        overrideKey: nil
    )

    init(
        device: USBDeviceIdentity?,
        isEnabled: Bool,
        isConnected: Bool = false,
        hasUnsafeLocation: Bool = false,
        requiresReselection: Bool = false,
        selectionId: String? = nil,
        matchStatus: USBDeviceMatchStatus? = nil,
        liveStatus: USBLiveStatus? = nil,
        environmentOverride: String? = nil,
        overrideKey: String? = nil
    ) {
        self.device = device
        self.isEnabled = isEnabled
        self.requiresReselection = requiresReselection
        self.selectionId = selectionId
        if let matchStatus {
            self.matchStatus = matchStatus
        } else if hasUnsafeLocation {
            self.matchStatus = .unsafeLocation
        } else if isConnected, let device {
            self.matchStatus = .connected(device)
        } else {
            self.matchStatus = .absent
        }
        self.liveStatus = liveStatus
        self.environmentOverride = environmentOverride
        self.overrideKey = overrideKey ?? (environmentOverride != nil ? USBPassthroughPolicy.environmentKey : nil)
    }

    static func make(
        preference: USBDevicePreference,
        connected: [USBDeviceIdentity],
        environment: [String: String],
        liveStatus: USBLiveStatus? = nil
    ) -> Self {
        let hostOverride = environment[USBPassthroughPolicy.environmentKey]
        let deviceOverride = environment[USBPassthroughPolicy.deviceEnvironmentKey]
        let overrideValue: String?
        let overrideKey: String?
        if let hostOverride, !hostOverride.isEmpty {
            overrideValue = hostOverride
            overrideKey = USBPassthroughPolicy.environmentKey
        } else if let deviceOverride, !deviceOverride.isEmpty {
            overrideValue = deviceOverride
            overrideKey = USBPassthroughPolicy.deviceEnvironmentKey
        } else {
            overrideValue = nil
            overrideKey = nil
        }
        let status: USBDeviceMatchStatus = preference.device.map {
            USBPassthroughPolicy.match($0, from: connected)
        } ?? .absent
        let locked = preference.requiresReselection
            || (preference.device?.survivesAnyPort == true && status == .ambiguous)
        return Self(
            device: preference.device,
            isEnabled: preference.isEnabled && preference.device != nil,
            requiresReselection: locked,
            selectionId: preference.selectionId,
            matchStatus: status,
            liveStatus: liveStatus,
            environmentOverride: overrideValue,
            overrideKey: overrideKey
        )
    }
}
