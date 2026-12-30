import AppKit
import Foundation
import ServiceManagement

struct USBServiceLayout: Equatable {
    static let fullAppServiceName = "dev.tryomarchy.usb"
    static let fullAppJobName = fullAppServiceName + ".plist"
    static let kitJobName = "launchd.plist"
    static let daemonName = "omarchy-usb-daemon"
    static let clientName = "omarchy-usb-client"
    static let serverName = "omarchy-usb-server"

    enum Registration: Equatable {
        case thisApp
        case embeddingApp
        case unavailable
    }

    let bundleURL: URL
    let resources: URL?
    let executableDirectory: URL?

    init(bundleURL: URL, resources: URL?, executableDirectory: URL?) {
        self.bundleURL = bundleURL
        self.resources = resources
        self.executableDirectory = executableDirectory
    }

    init(bundle: Bundle) {
        self.init(
            bundleURL: bundle.bundleURL,
            resources: bundle.resourceURL,
            executableDirectory: bundle.executableURL?.deletingLastPathComponent()
        )
    }

    var fullAppJob: URL {
        bundleURL.appendingPathComponent("Contents/Library/LaunchDaemons/\(Self.fullAppJobName)")
    }
    var payloads: URL? { resources?.appendingPathComponent("usb", isDirectory: true) }
    var server: URL? { payloads?.appendingPathComponent(Self.serverName) }
    var client: URL? { payloads?.appendingPathComponent(Self.clientName) }
    var kitJob: URL? { payloads?.appendingPathComponent(Self.kitJobName) }
    var daemon: URL? { executableDirectory?.appendingPathComponent(Self.daemonName) }

    var registration: Registration {
        if Self.isRegularFile(fullAppJob) { return .thisApp }
        let kit = [kitJob, client, server, daemon].compactMap { $0 }
        return kit.count == 4 && kit.allSatisfy(Self.isRegularFile) ? .embeddingApp : .unavailable
    }

    func availability(
        productName: String,
        check: (_ client: URL, _ resources: URL) -> String? = USBServiceCheck.run
    ) -> USBHelperAvailability {
        switch registration {
        case .thisApp:
            guard let client, let resources else {
                return .unavailable("USB helper is missing from this app.")
            }
            if let problem = check(client, resources) {
                return .unavailable(problem)
            }
            return .available
        case .embeddingApp:
            guard let client, let resources else {
                return .unavailable("USB helper is not available in \(productName).")
            }
            if let problem = check(client, resources) {
                fputs("[usb] \(problem)\n", stderr)
                return .unavailable("\(productName) has not set up its USB helper, or macOS has not approved it.")
            }
            return .available
        case .unavailable:
            return .unavailable("USB helper is not available in \(productName).")
        }
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var information = stat()
        return lstat(url.path, &information) == 0 && information.st_mode & S_IFMT == S_IFREG
    }
}

enum USBHelperAvailability: Equatable {
    case available
    case unavailable(String)
}

enum USBServiceCheck {
    static func run(client: URL, resources: URL) -> String? {
        let process = Process()
        process.executableURL = client
        process.arguments = ["check", resources.path]
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        do {
            try process.run()
        } catch {
            return "The USB helper client could not start: \(error.localizedDescription)"
        }
        let detail = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus != 0 else { return nil }
        let text = String(decoding: detail.prefix(4_096), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "USB helper did not respond." : text
    }
}

@MainActor
enum USBService {
    static let service = SMAppService.daemon(plistName: USBServiceLayout.fullAppJobName)
    private static var layout: USBServiceLayout { USBServiceLayout(bundle: .main) }

    static var statusText: String {
        switch service.status {
        case .enabled: return "USB helper approved (drives, serial adapters, webcams, audio, and phones supported)"
        case .requiresApproval: return "USB helper needs approval in System Settings"
        case .notRegistered: return "USB helper not set up (optional — only needed for macOS-managed devices)"
        case .notFound: return "USB helper has not been registered with macOS"
        @unknown default: return "USB helper status is unavailable"
        }
    }

    static func prepare() throws {
        if service.status == .notRegistered || service.status == .notFound {
            guard layout.registration == .thisApp else {
                throw HelperError.io("USB helper is missing from this app.")
            }
            do {
                try service.register()
            } catch {
                if service.status != .requiresApproval && service.status != .enabled {
                    let detail = error as NSError
                    throw HelperError.io("macOS could not register the USB helper (\(detail.domain), \(detail.code)): \(detail.localizedDescription)")
                }
            }
        }
        guard service.status == .enabled else {
            if service.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
                throw HelperError.io("Approve Try Omarchy’s USB helper in System Settings → General → Login Items & Extensions, then try again. This approval is needed once.")
            }
            throw HelperError.io(statusText)
        }
    }

    static func verifyConnection() async throws {
        guard let client = layout.client, let resources = layout.resources else {
            throw HelperError.io("USB helper is missing from this app.")
        }
        let problem = await Task.detached(priority: .userInitiated) {
            USBServiceCheck.run(client: client, resources: resources)
        }.value
        if let problem {
            throw HelperError.io(problem)
        }
    }

    static func remove() async throws {
        try await remove(
            status: { service.status },
            startDaemon: { try? await verifyConnection() },
            unregister: { try await service.unregister() }
        )
    }

    static func remove(
        status: () -> SMAppService.Status,
        lockPath: String = "/private/var/run/\(USBServiceLayout.fullAppServiceName).session",
        lockOwner: uid_t = 0,
        startDaemon: () async -> Void,
        unregister: () async throws -> Void
    ) async throws {
        let initialStatus = status()
        let unavailable = HelperError.io("Could not confirm that USB sharing has stopped. Quit Omarchy and try again after restarting your Mac.")
        switch initialStatus {
        case .notRegistered, .notFound: return
        case .enabled, .requiresApproval: break
        @unknown default: throw unavailable
        }

        func reserve() throws -> FileHandle? {
            let fd = open(lockPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if fd < 0 && errno == ENOENT { return nil }
            guard fd >= 0 else { throw unavailable }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == lockOwner, info.st_nlink == 1, info.st_mode & 0o022 == 0 else {
                throw unavailable
            }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                guard errno == EWOULDBLOCK else { throw unavailable }
                throw HelperError.io("The USB helper is busy. Turn off USB sharing in all running VMs before removing or repairing it.")
            }
            return handle
        }

        var reservation = try reserve()
        if reservation == nil && initialStatus == .enabled {
            await startDaemon()
            reservation = try reserve()
        }
        defer { try? reservation?.close() }
        try Task.checkCancellation()
        guard reservation != nil || (initialStatus == .requiresApproval && status() == .requiresApproval) else {
            throw unavailable
        }
        try await unregister()
    }

    static func repair() async throws {
        try await repair(
            isEnabled: service.status == .enabled,
            prepare: prepare,
            verify: verifyConnection,
            remove: remove
        )
    }

    static func repair(
        isEnabled: Bool,
        prepare: () throws -> Void,
        verify: () async throws -> Void,
        remove: () async throws -> Void
    ) async throws {
        if isEnabled {
            do {
                try await verify()
                return
            } catch {
                try await remove()
            }
        }
        try prepare()
        try await verify()
    }
}

struct USBServiceControls {
    let status: @MainActor () -> String
    let isReady: @MainActor () -> Bool
    let repair: (@MainActor () async throws -> Void)?
    let remove: (@MainActor () async throws -> Void)?
    let observe: (@MainActor (@escaping @MainActor () -> Void) -> () -> Void)?
    let refresh: (@MainActor () -> Void)?

    init(
        status: @escaping @MainActor () -> String,
        isReady: @escaping @MainActor () -> Bool,
        repair: (@MainActor () async throws -> Void)?,
        remove: (@MainActor () async throws -> Void)?,
        observe: (@MainActor (@escaping @MainActor () -> Void) -> () -> Void)? = nil,
        refresh: (@MainActor () -> Void)? = nil
    ) {
        self.status = status
        self.isReady = isReady
        self.repair = repair
        self.remove = remove
        self.observe = observe
        self.refresh = refresh
    }

    static var thisApp: Self {
        thisApp(canMutateService: { nil })
    }

    @MainActor
    static func liveSessionMutationBlocker(socketDirectory: URL?) -> String? {
        guard let socketDirectory else { return nil }
        guard USBControlPayload.isBridgeActive(in: socketDirectory) else { return nil }
        guard let live = USBPrivateJSONFile.read(
            USBLiveStatus.self,
            from: socketDirectory.appendingPathComponent("usb-status.json")
        ) else {
            return "Could not confirm whether a USB device is active in Omarchy. Turn off USB device sharing or quit Omarchy before removing or repairing the USB helper."
        }
        if live.state == .attached || live.state == .guestBusy || live.state == .connecting {
            return "Turn off USB device sharing or quit Omarchy before removing or repairing the USB helper so open drive writes can finish."
        }
        return nil
    }

    static func thisApp(
        canMutateService: @escaping @MainActor () -> String?,
        isServiceEnabled: @escaping @MainActor () -> Bool = { USBService.service.status == .enabled },
        performPrepare: @escaping @MainActor () throws -> Void = { try USBService.prepare() },
        performVerify: @escaping @MainActor () async throws -> Void = { try await USBService.verifyConnection() },
        performRemove: @escaping @MainActor () async throws -> Void = { try await USBService.remove() }
    ) -> Self {
        let guardedRemove: @MainActor () async throws -> Void = {
            if let reason = canMutateService() {
                throw HelperError.io(reason)
            }
            try await performRemove()
        }
        return Self(
            status: { USBService.statusText },
            isReady: isServiceEnabled,
            repair: {
                // Re-check right before unregistering inside repair() so a drive
                // that attached during async verifyConnection() is never yanked.
                try await USBService.repair(
                    isEnabled: isServiceEnabled(),
                    prepare: performPrepare,
                    verify: performVerify,
                    remove: guardedRemove
                )
            },
            remove: guardedRemove
        )
    }

    static func forRunMode(
        layout: USBServiceLayout,
        productName: String,
        canMutateService: @escaping @MainActor () -> String? = { nil },
        checkAvailability: (@Sendable () -> USBHelperAvailability)? = nil
    ) -> Self {
        if checkAvailability == nil, layout.registration == .thisApp {
            return .thisApp(canMutateService: canMutateService)
        }
        if checkAvailability == nil, layout.registration != .embeddingApp {
            let text = "Only driverless USB devices are available in \(productName)."
            return Self(status: { text }, isReady: { false }, repair: nil, remove: nil)
        }
        let probe: @Sendable () -> USBHelperAvailability = checkAvailability ?? {
            layout.availability(productName: productName)
        }
        // Cache helper status off the main actor. Reading `status` returns the
        // cached snapshot without spawning another check, preventing notification loops.
        final class CachedStatus: @unchecked Sendable {
            private let lock = NSLock()
            private var text = "Checking USB helper…"
            private var ready = false
            private var checking = false
            private var observers: [UUID: @MainActor () -> Void] = [:]

            func snapshot() -> (String, Bool) {
                lock.lock(); defer { lock.unlock() }
                return (text, ready)
            }

            func addObserver(_ handler: @escaping @MainActor () -> Void) -> () -> Void {
                let id = UUID()
                lock.lock()
                observers[id] = handler
                lock.unlock()
                return { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    self.observers.removeValue(forKey: id)
                    self.lock.unlock()
                }
            }

            func refresh(probe: @escaping @Sendable () -> USBHelperAvailability) {
                lock.lock()
                if checking { lock.unlock(); return }
                checking = true
                lock.unlock()
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    let availability = probe()
                    guard let self else { return }
                    self.lock.lock()
                    switch availability {
                    case .available:
                        self.text = "USB helper ready"
                        self.ready = true
                    case .unavailable(let reason):
                        self.text = reason
                        self.ready = false
                    }
                    self.checking = false
                    let callbacks = Array(self.observers.values)
                    self.lock.unlock()
                    guard !callbacks.isEmpty else { return }
                    Task { @MainActor in
                        for callback in callbacks { callback() }
                    }
                }
            }
        }
        let cache = CachedStatus()
        cache.refresh(probe: probe)
        return Self(
            status: { cache.snapshot().0 },
            isReady: { cache.snapshot().1 },
            repair: nil,
            remove: nil,
            observe: { handler in
                let cancel = cache.addObserver(handler)
                cache.refresh(probe: probe)
                return cancel
            },
            refresh: {
                cache.refresh(probe: probe)
            }
        )
    }
}
