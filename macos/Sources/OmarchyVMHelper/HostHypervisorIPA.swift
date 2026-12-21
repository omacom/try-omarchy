import Darwin
import Foundation

enum HostHypervisorIPA {
    private typealias MaxIPASizeFunction = @convention(c) (UnsafeMutablePointer<UInt32>) -> Int32

    static func maxBits() -> Int? {
        guard let handle = dlopen(
            "/System/Library/Frameworks/Hypervisor.framework/Hypervisor",
            RTLD_LAZY | RTLD_LOCAL
        ) else {
            return nil
        }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "hv_vm_config_get_max_ipa_size") else {
            return nil
        }
        let getMaxIPASize = unsafeBitCast(symbol, to: MaxIPASizeFunction.self)
        var bits: UInt32 = 0
        guard getMaxIPASize(&bits) == 0, bits >= 32, bits <= 48 else {
            return nil
        }
        return Int(bits)
    }
}
