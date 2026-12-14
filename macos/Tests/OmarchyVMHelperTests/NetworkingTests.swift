import Foundation
import Testing
@testable import OmarchyVMHelper

@Suite("Networking policy")
struct NetworkingTests {
    @Test("An unavailable adapter offers specific recovery even with a generic bridge error", arguments: [
        "[qemu-gpu] The selected bridge interface is unavailable. Choose another interface or NAT.",
        "The selected bridge interface is unavailable.\n[qemu-gpu] Bridged networking could not start."
    ])
    func unavailableAdapterStartupFailure(output: String) throws {
        let message = try #require(NetworkStartupFailure.message(standardError: output))
        #expect(message.contains("Reconnect it"))
        #expect(message.contains("Shared connection (NAT)"))
        #expect(!message.contains("Repair"))
        #expect(!message.contains("Reinstall"))
    }

    @Test("A concurrent bridge failure offers recovery without reinstalling")
    func concurrentStartupFailure() throws {
        let output = "Another bridged session is still active or finishing cleanup.\n[qemu-gpu] Bridged networking could not start."
        let message = try #require(NetworkStartupFailure.message(standardError: output))
        #expect(message.contains("Another bridged Omarchy VM"))
        #expect(message.contains("choose NAT"))
        #expect(!message.contains("Repair"))
        #expect(NetworkStartupFailure.message(standardError: "unrelated startup failure") == nil)
    }

    @Test("Wi-Fi compatibility follows host support and interface type")
    func automaticCompatibility() {
        #expect(VMNetworkPolicy.requiresWiFiCompatibility(isWiFi: true, supported: true))
        #expect(!VMNetworkPolicy.requiresWiFiCompatibility(isWiFi: false, supported: true))
        #expect(!VMNetworkPolicy.requiresWiFiCompatibility(isWiFi: true, supported: false))
        #expect(!VMNetworkPolicy.requiresWiFiCompatibility(isWiFi: false, supported: false))
    }

    @Test("NAT clears inherited bridge flags while retaining forwards")
    func natEnvironment() {
        let base = Dictionary(uniqueKeysWithValues: VMNetworkPolicy.keys.map { ($0, "inherited") })
            .merging([
                PortForwardPolicy.environmentKey: "tcp:2222:22",
                "KEEP": "yes",
                VMNetworkPolicy.addressingKey: "manual",
            ]) { _, new in new }
        let result = VMNetworkPolicy.environment(base: base, preferences: .init())
        #expect(result[VMNetworkPolicy.modeKey] == "nat")
        #expect(result[VMNetworkPolicy.interfaceKey] == nil)
        #expect(result[VMNetworkPolicy.compatibilityKey] == nil)
        #expect(result[VMNetworkPolicy.sshKey] == nil)
        #expect(result[VMNetworkPolicy.addressingKey] == nil)
        #expect(result[VMNetworkPolicy.addressKey] == nil)
        #expect(result[VMNetworkPolicy.dnsKey] == nil)
        #expect(result[PortForwardPolicy.environmentKey] == "tcp:2222:22")
        #expect(result["KEEP"] == "yes")
        #expect(result[VMNetworkPolicy.ownerKey] == String(ProcessInfo.processInfo.processIdentifier))
    }

    @Test("Bridging requires separate explicit SSH and compatibility choices")
    func bridgeEnvironment() {
        var preferences = VMNetworkPreferences(mode: .bridged, interface: "en0")
        let base = [PortForwardPolicy.environmentKey: "tcp:2222:22"]
        var result = VMNetworkPolicy.environment(base: base, preferences: preferences)
        #expect(result[PortForwardPolicy.environmentKey] == nil)
        #expect(result[VMNetworkPolicy.sshKey] == "0")
        #expect(result[VMNetworkPolicy.compatibilityKey] == "0")
        preferences.bridgedSSH = true
        preferences.wifiCompatibility = true
        result = VMNetworkPolicy.environment(base: base, preferences: preferences)
        #expect(result[VMNetworkPolicy.sshKey] == "1")
        #expect(result[VMNetworkPolicy.compatibilityKey] == "1")
        #expect(base[PortForwardPolicy.environmentKey] == "tcp:2222:22")
    }

    @Test("Preferences survive relaunch and malformed versions fall back to NAT")
    func persistence() throws {
        let name = "network-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = VMNetworkPreferenceStore(defaults: defaults)
        #expect(store.load() == VMNetworkPreferences())
        let preferences = VMNetworkPreferences(mode: .bridged, interface: "en0", wifiCompatibility: true, bridgedSSH: true)
        try store.save(preferences)
        #expect(VMNetworkPreferenceStore(defaults: defaults).load() == preferences)
        defaults.set(Data("{\"version\":99}".utf8), forKey: VMNetworkPreferenceStore.key)
        #expect(store.load() == VMNetworkPreferences())
        defaults.set(Data("invalid".utf8), forKey: VMNetworkPreferenceStore.key)
        #expect(store.load() == VMNetworkPreferences())
    }

    @Test("Interface arguments reject delimiters and shell syntax", arguments: ["", "../en0", "en0,mode=shared", "en0\n", "$(id)", "-en0", String(repeating: "a", count: 33)])
    func invalidInterfaces(_ interface: String) {
        #expect(!VMNetworkPolicy.validInterface(interface))
    }

    @Test("Old bridged preferences load when join keys are absent")
    func oldBridgedPreferencesOmitJoinKeys() throws {
        let name = "network-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let json = """
        {"version":1,"preferences":{"mode":"bridged","interface":"en0","wifiCompatibility":true,"bridgedSSH":false,"future":true}}
        """
        defaults.set(Data(json.utf8), forKey: VMNetworkPreferenceStore.key)
        let loaded = VMNetworkPreferenceStore(defaults: defaults).load()
        #expect(loaded == VMNetworkPreferences(mode: .bridged, interface: "en0", wifiCompatibility: true, bridgedSSH: false))
        #expect(loaded.addressing == .manual)
        #expect(loaded.address == "")
        #expect(loaded.prefix == 24)
        #expect(loaded.gateway == "")
        #expect(loaded.dns == [])
    }

    @Test("Join manual accepts one subnet and rejects the addresses that are not hosts")
    func joinManualAddress() throws {
        func error(_ address: String, prefix: Int = 24, gateway: String = "192.0.2.1",
                   dns: [String] = [], bridge: String? = "192.0.2.2", interface: String = "bridge0") -> String? {
            VMNetworkPolicy.joinConfigurationError(VMNetworkPreferences(
                mode: .join, interface: interface, addressing: .manual, address: address, prefix: prefix,
                gateway: gateway, dns: dns), bridgeAddress: bridge)
        }
        #expect(error("192.0.2.50") == nil)
        #expect(error("192.0.2.50", gateway: "") == nil)
        #expect(error("192.0.2.50", gateway: "", dns: ["192.0.2.53"]) == nil)
        #expect(error("192.0.2.50", dns: ["192.0.2.1", "192.0.2.53"]) == nil)
        #expect(error("192.0.2.2", bridge: nil) == nil)
        #expect(error("not-an-ip", gateway: "") == VMNetworkPolicy.joinAddressFormatError)
        #expect(error("192.0.2.50", gateway: "not-a-gateway") == VMNetworkPolicy.joinGatewayFormatError)
        #expect(error("192.0.2.0") == VMNetworkPolicy.joinNetworkAddressError)
        #expect(error("192.0.2.0", gateway: "") == VMNetworkPolicy.joinNetworkAddressError)
        #expect(error("192.0.2.255") == VMNetworkPolicy.joinBroadcastError)
        #expect(error("192.0.2.50", prefix: 0) == VMNetworkPolicy.joinPrefixError)
        #expect(error("192.0.2.50", prefix: 31) == VMNetworkPolicy.joinPrefixError)
        #expect(error("192.0.2.1") == VMNetworkPolicy.joinGatewayIsAddressError)
        #expect(error("192.0.2.2") == VMNetworkPolicy.joinBridgeAddressError)
        #expect(error("192.0.2.2", gateway: "") == VMNetworkPolicy.joinBridgeAddressError)
        #expect(error("192.0.2.50", gateway: "198.51.100.1") == VMNetworkPolicy.joinGatewayOutsideError)
        #expect(error("192.0.2.50", gateway: "192.0.2.0") == VMNetworkPolicy.joinGatewayHostError)
        #expect(error("192.0.2.50", gateway: "192.0.2.255") == VMNetworkPolicy.joinGatewayHostError)
        #expect(error("192.0.2.50", dns: ["names.example"]) == VMNetworkPolicy.joinDNSError)
        #expect(error("192.0.2.50", interface: "1bad") == VMNetworkPolicy.joinInterfaceError)

        #expect(VMNetworkPolicy.joinFieldError(interface: "bridge0", addressing: .manual, address: "192.0.2.50",
                                               prefixText: "24", gateway: "", dnsText: "192.0.2.53",
                                               bridgeAddress: "192.0.2.2") == nil)
        #expect(VMNetworkPolicy.joinFieldError(interface: "bridge0", addressing: .manual, address: "192.0.2.50",
                                               prefixText: "24", gateway: "bad", dnsText: "",
                                               bridgeAddress: "192.0.2.2") == VMNetworkPolicy.joinGatewayFormatError)
        let dhcp = VMNetworkPreferences(mode: .join, interface: "bridge0", addressing: .dhcp, address: "", prefix: 0)
        #expect(VMNetworkPolicy.joinConfigurationError(dhcp, bridgeAddress: nil) == nil)
        #expect(VMNetworkPolicy.subnetCIDR(address: "192.0.2.50", prefix: 24) == "192.0.2.0/24")
        var mask = in_addr()
        #expect(inet_pton(AF_INET, "255.255.255.0", &mask) == 1)
        #expect(VMNetworkPolicy.ipv4PrefixLength(mask) == 24)
    }

    @Test("Join manual publishes addressing and drops port forwards")
    func joinEnvironment() {
        var preferences = VMNetworkPreferences(
            mode: .join, interface: "bridge0", wifiCompatibility: true, bridgedSSH: true, addressing: .manual,
            address: "192.0.2.50", prefix: 24, gateway: "192.0.2.1", dns: ["192.0.2.1", "192.0.2.53"])
        let base = [PortForwardPolicy.environmentKey: "tcp:2222:22", VMNetworkPolicy.addressingKey: "stale",
                    VMNetworkPolicy.gatewayKey: "198.51.100.1"]
        let result = VMNetworkPolicy.environment(base: base, preferences: preferences)
        #expect(result[VMNetworkPolicy.modeKey] == "join")
        #expect(result[VMNetworkPolicy.interfaceKey] == "bridge0")
        #expect(result[VMNetworkPolicy.compatibilityKey] == "0")
        #expect(result[VMNetworkPolicy.sshKey] == "1")
        #expect(result[VMNetworkPolicy.addressingKey] == "manual")
        #expect(result[VMNetworkPolicy.addressKey] == "192.0.2.50")
        #expect(result[VMNetworkPolicy.prefixKey] == "24")
        #expect(result[VMNetworkPolicy.gatewayKey] == "192.0.2.1")
        #expect(result[VMNetworkPolicy.dnsKey] == "192.0.2.1,192.0.2.53")
        #expect(result[PortForwardPolicy.environmentKey] == nil)
        preferences.gateway = "   "
        let routerFreeWithDNS = VMNetworkPolicy.environment(base: base, preferences: preferences)
        #expect(routerFreeWithDNS[VMNetworkPolicy.gatewayKey] == nil)
        #expect(routerFreeWithDNS[VMNetworkPolicy.dnsKey] == "192.0.2.1,192.0.2.53")
        preferences.gateway = ""
        preferences.dns = []
        let routerFree = VMNetworkPolicy.environment(base: base, preferences: preferences)
        #expect(routerFree[VMNetworkPolicy.gatewayKey] == nil)
        #expect(routerFree[VMNetworkPolicy.dnsKey] == nil)
        preferences.addressing = .dhcp
        let dhcp = VMNetworkPolicy.environment(base: base, preferences: preferences)
        #expect(dhcp[VMNetworkPolicy.addressingKey] == "dhcp")
        #expect(dhcp[VMNetworkPolicy.addressKey] == nil)
        #expect(dhcp[VMNetworkPolicy.gatewayKey] == nil)
        #expect(dhcp[PortForwardPolicy.environmentKey] == nil)
    }

    @Test("Join summary names the live subnet, or warns when that bridge is gone")
    func joinNetworkSummary() {
        let live = VMHostBridge(name: "bridge0", title: "192.0.2.0/24 · bridge0", localizedName: nil,
                                cidr: "192.0.2.0/24", address: "192.0.2.2", prefix: 24, isActive: true)
        var join = VMNetworkPreferences(mode: .join, interface: "bridge0", addressing: .manual,
                                        address: "192.0.2.50", prefix: 24, gateway: "192.0.2.1")
        #expect(LauncherState.networkSummary(join, bridgeAvailable: false, serviceEnabled: true, hostBridges: [live])
            == ("On 192.0.2.0/24 via bridge0 · 192.0.2.50/24", nil))
        #expect(LauncherState.networkSummary(join, bridgeAvailable: false, serviceEnabled: false, hostBridges: [live])
            == ("On 192.0.2.0/24 via bridge0 · 192.0.2.50/24", "Networking helper setup required"))
        join.addressing = .dhcp
        #expect(LauncherState.networkSummary(join, bridgeAvailable: true, serviceEnabled: true, hostBridges: [live]).detail
            == "On 192.0.2.0/24 via bridge0 · DHCP")
        join.interface = "missing0"
        join.addressing = .manual
        let missing = LauncherState.networkSummary(join, bridgeAvailable: true, serviceEnabled: true, hostBridges: [live])
        #expect(missing.detail == "On 192.0.2.0/24 via missing0 · 192.0.2.50/24")
        #expect(missing.warning == "That network is not on this Mac — Omarchy will start offline")
        join.addressing = .dhcp
        let missingDHCP = LauncherState.networkSummary(join, bridgeAvailable: true, serviceEnabled: true, hostBridges: [live])
        #expect(missingDHCP.detail == "On missing0 · DHCP")
        #expect(missingDHCP.warning == "That network is not on this Mac — Omarchy will start offline")
        let down = VMHostBridge(name: "bridge0", title: "", localizedName: "Office", cidr: "198.51.100.0/24",
                                address: "198.51.100.2", prefix: 24, isActive: false)
        join.interface = "bridge0"
        join.addressing = .manual
        let inactive = LauncherState.networkSummary(join, bridgeAvailable: true, serviceEnabled: true, hostBridges: [down])
        #expect(inactive.detail == "On 198.51.100.0/24 via bridge0 · 192.0.2.50/24")
        #expect(inactive.warning == "That bridge is inactive — Omarchy will start offline")
        let unaddressed = VMHostBridge(name: "bridge0", title: "", localizedName: nil, cidr: nil,
                                       address: nil, prefix: nil, isActive: true)
        let noAddress = LauncherState.networkSummary(join, bridgeAvailable: true, serviceEnabled: true, hostBridges: [unaddressed])
        #expect(noAddress.warning == "That bridge has no address — Omarchy will start offline")
        #expect(VMHostBridges.menuTitle(name: "bridge0", localizedName: "Office", cidr: "192.0.2.0/24", isActive: true)
            == "Office · 192.0.2.0/24 · bridge0")
        #expect(VMHostBridges.menuTitle(name: "bridge0", localizedName: "bridge0", cidr: nil, isActive: false)
            == "No address · bridge0 · Inactive")
        #expect(VMHostBridges.menuTitle(name: "bridge0", localizedName: nil, cidr: "192.0.2.0/24", isActive: true)
            == "192.0.2.0/24 · bridge0")
    }

    @Test("A broken join payload stays join and does not become NAT")
    func brokenJoinDoesNotBecomeNAT() throws {
        let name = "network-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let json = #"{"version":1,"preferences":{"mode":"join","addressing":"nope"}}"#
        defaults.set(Data(json.utf8), forKey: VMNetworkPreferenceStore.key)
        let loaded = VMNetworkPreferenceStore(defaults: defaults).load()
        #expect(loaded.mode == .join)
        #expect(VMNetworkPolicy.joinConfigurationError(loaded, bridgeAddress: nil) != nil)
    }

    @Test("Saving join rejects a prefix the policy rejects")
    func saveJoinValidates() throws {
        let name = "network-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = VMNetworkPreferenceStore(defaults: defaults)
        let bad = VMNetworkPreferences(mode: .join, interface: "bridge0", addressing: .manual,
                                       address: "192.0.2.50", prefix: 31, gateway: "192.0.2.1")
        do {
            try store.save(bad)
            Issue.record("saved an invalid join configuration")
        } catch let error as HelperError {
            #expect(error.errorDescription?.contains(VMNetworkPolicy.joinPrefixError) == true)
        }
        let good = VMNetworkPreferences(mode: .join, interface: " notabridge ", addressing: .manual,
                                        address: " 192.0.2.50 ", prefix: 24, gateway: " 192.0.2.1 ",
                                        dns: [" 1.1.1.1 "])
        try store.save(good)
        #expect(store.load() == VMNetworkPreferences(mode: .join, interface: "notabridge", addressing: .manual,
                                                     address: "192.0.2.50", prefix: 24, gateway: "192.0.2.1",
                                                     dns: ["1.1.1.1"]))
        let routerFree = VMNetworkPreferences(mode: .join, interface: " notabridge ", addressing: .manual,
                                              address: " 192.0.2.50 ", prefix: 24, gateway: "   ", dns: [])
        try store.save(routerFree)
        #expect(store.load() == VMNetworkPreferences(mode: .join, interface: "notabridge", addressing: .manual,
                                                     address: "192.0.2.50", prefix: 24, gateway: "", dns: []))
    }

    @Test("Join confirmation triggers when switching bridges, changing addresses, or leaving join")
    func joinConfirmationCopy() {
        let nat = VMNetworkPreferences(mode: .nat)
        let bridge0 = VMNetworkPreferences(mode: .join, interface: "bridge0", addressing: .dhcp)
        let bridge1 = VMNetworkPreferences(mode: .join, interface: "bridge1", addressing: .dhcp)
        let manual = VMNetworkPreferences(mode: .join, interface: "bridge0", addressing: .manual,
                                          address: "192.0.2.50", prefix: 24, gateway: "192.0.2.1")
        #expect(NetworkEditor.confirmationCopy(from: nat, to: bridge0) != nil)
        #expect(NetworkEditor.confirmationCopy(from: bridge0, to: bridge0) == nil)
        #expect(NetworkEditor.confirmationCopy(from: bridge0, to: bridge1) != nil)
        #expect(NetworkEditor.confirmationCopy(from: bridge0, to: manual) != nil)
        #expect(NetworkEditor.confirmationCopy(from: bridge0, to: nat) != nil)
        #expect(NetworkEditor.confirmationCopy(from: nat, to: nat) == nil)
    }
}
