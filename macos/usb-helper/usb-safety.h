#ifndef OMARCHY_USB_SAFETY_H
#define OMARCHY_USB_SAFETY_H

#include <CommonCrypto/CommonDigest.h>
#include <ctype.h>
#include <limits.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef USB_SAFETY_NO_FRAMEWORKS
#include <CoreFoundation/CoreFoundation.h>
#include <DiskArbitration/DiskArbitration.h>
#include <IOKit/IOBSD.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/storage/IOMedia.h>
#include <dispatch/dispatch.h>
#include <sys/mount.h>
#endif

enum {
    USB_SAFETY_OK = 0,
    USB_SAFETY_HUB = 1,
    USB_SAFETY_BUILT_IN = 2,
    USB_SAFETY_NON_REMOVABLE = 3,
    USB_SAFETY_BOOT_DISK = 4,
    USB_SAFETY_VM_DISK = 5,
};

enum {
    USB_UNMOUNT_OK = 0,
    USB_UNMOUNT_BUSY = 1,
    USB_UNMOUNT_ERROR = 2,
};

static inline bool usb_matches_payload(const char *resources, const char *name, const char *expected) {
    if (!resources || !name || !expected || strlen(expected) != 64) return false;
    char path[PATH_MAX];
    if (snprintf(path, sizeof(path), "%s/usb/%s", resources, name) >= (int)sizeof(path)) return false;
    FILE *file = fopen(path, "rb");
    if (!file) return false;
    CC_SHA256_CTX hash;
    CC_SHA256_Init(&hash);
    unsigned char buffer[16384], digest[CC_SHA256_DIGEST_LENGTH];
    size_t count;
    while ((count = fread(buffer, 1, sizeof(buffer), file)) > 0) CC_SHA256_Update(&hash, buffer, (CC_LONG)count);
    bool valid = !ferror(file);
    fclose(file);
    CC_SHA256_Final(digest, &hash);
    char hex[65];
    for (size_t i = 0; i < sizeof(digest); ++i) sprintf(hex + 2 * i, "%02x", digest[i]);
    return valid && !strcmp(hex, expected);
}

static inline bool usb_location_decode(uint32_t location, uint8_t *bus, uint8_t ports[6], size_t *port_count) {
    if (location == 0) return false;
    uint8_t b = (uint8_t)((location >> 24) & 0xFF);
    size_t count = 0;
    bool saw_zero = false;
    for (int shift = 20; shift >= 0; shift -= 4) {
        uint8_t nibble = (uint8_t)((location >> shift) & 0xF);
        if (nibble == 0) {
            saw_zero = true;
        } else {
            if (saw_zero) return false;
            ports[count++] = nibble;
        }
    }
    if (count == 0) return false;
    if (bus) *bus = b;
    if (port_count) *port_count = count;
    return true;
}

static inline bool usb_valid_serial_string(const char *raw) {
    if (!raw) return false;
    while (*raw && isspace((unsigned char)*raw)) raw++;
    size_t len = strlen(raw);
    while (len > 0 && isspace((unsigned char)raw[len - 1])) len--;
    if (len <= 1 || len > 128) return false;
    char lower[129];
    bool all_same = true;
    for (size_t i = 0; i < len; ++i) {
        unsigned char c = (unsigned char)raw[i];
        if (c < 0x20 || c == 0x7F) return false;
        lower[i] = (char)tolower(c);
        if (i > 0 && lower[i] != lower[0]) all_same = false;
    }
    lower[len] = '\0';
    if (all_same) return false;
    static const char *const placeholders[] = {
        "none", "n/a", "na", "unknown", "default", "serial", "null", "uninitialized", "placeholder", NULL
    };
    for (size_t i = 0; placeholders[i]; ++i) {
        if (strcmp(lower, placeholders[i]) == 0) return false;
    }
    return true;
}

static inline bool usb_decode_hex_serial(const char *hex, char *out, size_t out_len) {
    if (!hex || !out || out_len < 2) return false;
    size_t hlen = strlen(hex);
    if (hlen < 2 || hlen > 256 || (hlen % 2) != 0) return false;
    size_t n = hlen / 2;
    if (n >= out_len) return false;
    for (size_t i = 0; i < n; ++i) {
        char pair[3] = {hex[2 * i], hex[2 * i + 1], '\0'};
        if (!isxdigit((unsigned char)pair[0]) || !isxdigit((unsigned char)pair[1])) return false;
        out[i] = (char)strtoul(pair, NULL, 16);
    }
    out[n] = '\0';
    return usb_valid_serial_string(out);
}

static inline bool usb_serial_matches_spec(const char *actual_raw, const char *spec) {
    if (!spec || !*spec) return true;
    char trimmed[129] = {0};
    bool actual_valid = false;
    if (actual_raw) {
        const char *p = actual_raw;
        while (*p && isspace((unsigned char)*p)) p++;
        size_t len = strlen(p);
        while (len > 0 && isspace((unsigned char)p[len - 1])) len--;
        if (len > 0 && len < sizeof(trimmed)) {
            memcpy(trimmed, p, len);
            trimmed[len] = '\0';
            actual_valid = usb_valid_serial_string(trimmed);
        }
    }
    if (strcmp(spec, "none") == 0) {
        return !actual_valid;
    }
    if (strncmp(spec, "hex:", 4) != 0) return false;
    char expected[129];
    if (!usb_decode_hex_serial(spec + 4, expected, sizeof(expected))) return false;
    return actual_valid && strcmp(trimmed, expected) == 0;
}

static inline bool usb_validate_device_ids(uint32_t vid, uint32_t pid, uint32_t location) {
    if (vid > 0xFFFF || pid > 0xFFFF) return false;
    uint8_t bus = 0, ports[6] = {0};
    size_t count = 0;
    return usb_location_decode(location, &bus, ports, &count);
}

static inline int usb_safety_check_properties(
    int device_class,
    bool built_in,
    bool non_removable,
    uint32_t location,
    uint32_t boot_disk_location,
    uint32_t vm_disk_location
) {
    if (device_class == 9) return USB_SAFETY_HUB;
    if (built_in) return USB_SAFETY_BUILT_IN;
    if (non_removable) return USB_SAFETY_NON_REMOVABLE;
    if (boot_disk_location != 0 && location == boot_disk_location) return USB_SAFETY_BOOT_DISK;
    if (vm_disk_location != 0 && location == vm_disk_location) return USB_SAFETY_VM_DISK;
    return USB_SAFETY_OK;
}

static inline const char *usb_safety_reason(int code) {
    switch (code) {
    case USB_SAFETY_HUB: return "USB hubs cannot be passed through to Omarchy.";
    case USB_SAFETY_BUILT_IN: return "Built-in Mac devices cannot be passed through to Omarchy.";
    case USB_SAFETY_NON_REMOVABLE: return "Non-removable Mac devices cannot be passed through to Omarchy.";
    case USB_SAFETY_BOOT_DISK: return "The disk holding macOS cannot be passed through to Omarchy.";
    case USB_SAFETY_VM_DISK: return "The disk holding this Omarchy VM cannot be passed through to Omarchy.";
    default: return "This USB device cannot be passed through to Omarchy.";
    }
}

#ifndef USB_SAFETY_NO_FRAMEWORKS

static inline bool usb_cf_uint32(CFDictionaryRef dict, CFStringRef key, uint32_t *out) {
    CFTypeRef value = CFDictionaryGetValue(dict, key);
    if (!value || CFGetTypeID(value) != CFNumberGetTypeID()) return false;
    int64_t num = 0;
    if (!CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &num)) return false;
    if (num < 0 || num > (int64_t)UINT32_MAX) return false;
    *out = (uint32_t)num;
    return true;
}

static inline bool usb_cf_truthy(CFDictionaryRef dict, CFStringRef key) {
    CFTypeRef value = CFDictionaryGetValue(dict, key);
    if (!value) return false;
    if (CFGetTypeID(value) == CFBooleanGetTypeID()) return CFBooleanGetValue((CFBooleanRef)value);
    if (CFGetTypeID(value) == CFNumberGetTypeID()) {
        int64_t num = 0;
        return CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &num) && num != 0;
    }
    if (CFGetTypeID(value) == CFStringGetTypeID()) {
        return CFStringCompare((CFStringRef)value, CFSTR("yes"), kCFCompareCaseInsensitive) == kCFCompareEqualTo;
    }
    return false;
}

static inline uint32_t usb_iokit_ancestor_location_checked(io_registry_entry_t entry, bool *out_error) {
    if (out_error) *out_error = false;
    io_registry_entry_t root_entry = IORegistryGetRootEntry(kIOMainPortDefault);
    io_registry_entry_t current = entry;
    IOObjectRetain(current);
    uint32_t result = 0;
    for (int depth = 0; depth < 64 && current != IO_OBJECT_NULL; ++depth) {
        if (IOObjectConformsTo(current, "IOUSBHostDevice")) {
            CFTypeRef prop = IORegistryEntryCreateCFProperty(current, CFSTR("locationID"), kCFAllocatorDefault, 0);
            if (prop && CFGetTypeID(prop) == CFNumberGetTypeID()) {
                int64_t num = 0;
                if (CFNumberGetValue((CFNumberRef)prop, kCFNumberSInt64Type, &num) && num > 0 && num <= (int64_t)UINT32_MAX) {
                    result = (uint32_t)num;
                }
            }
            if (prop) CFRelease(prop);
            IOObjectRelease(current);
            if (root_entry != IO_OBJECT_NULL) IOObjectRelease(root_entry);
            if (result == 0 && out_error) *out_error = true;
            return result;
        }
        if (root_entry != IO_OBJECT_NULL && IOObjectIsEqualTo(current, root_entry)) {
            IOObjectRelease(current);
            IOObjectRelease(root_entry);
            return 0;
        }
        io_registry_entry_t parent = IO_OBJECT_NULL;
        kern_return_t kr = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent);
        IOObjectRelease(current);
        if (kr != KERN_SUCCESS) {
            if (root_entry != IO_OBJECT_NULL) IOObjectRelease(root_entry);
            if (out_error) *out_error = true;
            return 0;
        }
        current = parent;
    }
    if (root_entry != IO_OBJECT_NULL) IOObjectRelease(root_entry);
    if (current != IO_OBJECT_NULL) {
        IOObjectRelease(current);
        if (out_error) *out_error = true;
    }
    return 0;
}

static inline uint32_t usb_iokit_ancestor_location(io_registry_entry_t entry) {
    return usb_iokit_ancestor_location_checked(entry, NULL);
}

static inline uint32_t usb_iokit_backing_location_for_path(const char *path) {
    if (!path || !*path) return 0;
    struct statfs fs;
    if (statfs(path, &fs) != 0) return 0;
    const char *bsd = fs.f_mntfromname;
    if (strncmp(bsd, "/dev/", 5) == 0) bsd += 5;
    if (!*bsd) return 0;
    DASessionRef session = DASessionCreate(kCFAllocatorDefault);
    if (!session) return 0;
    DADiskRef disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd);
    if (!disk) {
        // APFS sealed system snapshots mount as diskNsMsK; strip the trailing snapshot slice.
        char parent_bsd[128];
        snprintf(parent_bsd, sizeof(parent_bsd), "%s", bsd);
        char *last_s = strrchr(parent_bsd, 's');
        if (last_s && last_s > parent_bsd + 4 && strspn(last_s + 1, "0123456789") == strlen(last_s + 1)) {
            *last_s = '\0';
            disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, parent_bsd);
        }
    }
    uint32_t location = 0;
    if (disk) {
        io_service_t media = DADiskCopyIOMedia(disk);
        if (media != IO_OBJECT_NULL) {
            location = usb_iokit_ancestor_location(media);
            IOObjectRelease(media);
        }
        CFRelease(disk);
    }
    CFRelease(session);
    return location;
}

static inline bool usb_iokit_inspect_location(
    uint32_t location,
    uint16_t vid,
    uint16_t pid,
    int *out_class,
    bool *out_built_in,
    bool *out_non_removable,
    char *out_serial,
    size_t out_serial_len
) {
    if (out_serial && out_serial_len > 0) out_serial[0] = '\0';
    CFMutableDictionaryRef matching = IOServiceMatching("IOUSBHostDevice");
    if (!matching) return false;
    io_iterator_t iterator = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) != KERN_SUCCESS) return false;
    bool found = false;
    io_service_t service = IO_OBJECT_NULL;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        CFMutableDictionaryRef props = NULL;
        if (IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
            uint32_t dev_loc = 0, dev_vid = 0, dev_pid = 0, dev_class = 0;
            if (usb_cf_uint32(props, CFSTR("locationID"), &dev_loc) &&
                usb_cf_uint32(props, CFSTR("idVendor"), &dev_vid) &&
                usb_cf_uint32(props, CFSTR("idProduct"), &dev_pid) &&
                dev_loc == location && dev_vid == vid && dev_pid == pid) {
                (void)usb_cf_uint32(props, CFSTR("bDeviceClass"), &dev_class);
                if (out_class) *out_class = (int)dev_class;
                if (out_built_in) *out_built_in = usb_cf_truthy(props, CFSTR("Built-In")) ||
                    usb_cf_truthy(props, CFSTR("BuiltIn"));
                if (out_non_removable) *out_non_removable = usb_cf_truthy(props, CFSTR("NonRemovable")) ||
                    usb_cf_truthy(props, CFSTR("kUSBDevicePropertyNonRemovable"));
                if (out_serial && out_serial_len > 0) {
                    CFTypeRef ser = CFDictionaryGetValue(props, CFSTR("USB Serial Number"));
                    if (!ser) ser = CFDictionaryGetValue(props, CFSTR("kUSBSerialNumberString"));
                    if (ser && CFGetTypeID(ser) == CFStringGetTypeID()) {
                        (void)CFStringGetCString((CFStringRef)ser, out_serial, (CFIndex)out_serial_len, kCFStringEncodingUTF8);
                    }
                }
                found = true;
            }
            CFRelease(props);
        }
        IOObjectRelease(service);
        if (found) break;
    }
    IOObjectRelease(iterator);
    return found;
}

struct usb_unmount_ctx {
    dispatch_semaphore_t sem;
    int result;
    bool unmounted_any;
    char volume[128];
};

static inline void usb_unmount_callback(DADiskRef disk, DADissenterRef dissenter, void *context) {
    struct usb_unmount_ctx *ctx = (struct usb_unmount_ctx *)context;
    if (!dissenter) {
        ctx->result = USB_UNMOUNT_OK;
        ctx->unmounted_any = true;
    } else {
        DAReturn status = DADissenterGetStatus(dissenter);
        if (status == kDAReturnNotMounted) {
            ctx->result = USB_UNMOUNT_OK;
        } else {
            ctx->result = (status == kDAReturnBusy || status == kDAReturnExclusiveAccess)
                ? USB_UNMOUNT_BUSY : USB_UNMOUNT_ERROR;
            if (disk && ctx->volume[0] == '\0') {
                CFDictionaryRef desc = DADiskCopyDescription(disk);
                if (desc) {
                    CFStringRef name = (CFStringRef)CFDictionaryGetValue(desc, kDADiskDescriptionVolumeNameKey);
                    if (name && CFGetTypeID(name) == CFStringGetTypeID()) {
                        CFStringGetCString(name, ctx->volume, sizeof(ctx->volume), kCFStringEncodingUTF8);
                    }
                    CFRelease(desc);
                }
            }
        }
    }
    dispatch_semaphore_signal(ctx->sem);
}

static inline int usb_iokit_depth_to_usb(io_registry_entry_t entry) {
    io_registry_entry_t current = entry;
    IOObjectRetain(current);
    for (int depth = 0; depth < 64 && current != IO_OBJECT_NULL; ++depth) {
        if (IOObjectConformsTo(current, "IOUSBHostDevice")) {
            IOObjectRelease(current);
            return depth;
        }
        io_registry_entry_t parent = IO_OBJECT_NULL;
        kern_return_t kr = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent);
        IOObjectRelease(current);
        if (kr != KERN_SUCCESS) break;
        current = parent;
    }
    return -1;
}

static inline int usb_unmount_device_volumes(
    uint32_t location,
    volatile sig_atomic_t *stop_flag,
    bool *out_unmounted_any,
    char *errbuf,
    size_t errlen
) {
    if (out_unmounted_any) *out_unmounted_any = false;
    if (errbuf && errlen > 0) errbuf[0] = '\0';
    CFMutableDictionaryRef matching = IOServiceMatching("IOMedia");
    if (!matching) {
        if (errbuf && errlen > 0) snprintf(errbuf, errlen, "Could not inspect macOS volumes before attaching this device.");
        return USB_UNMOUNT_ERROR;
    }
    CFDictionarySetValue(matching, CFSTR(kIOMediaWholeKey), kCFBooleanTrue);
    io_iterator_t iterator = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) != KERN_SUCCESS) {
        if (errbuf && errlen > 0) snprintf(errbuf, errlen, "Could not inspect macOS volumes before attaching this device.");
        return USB_UNMOUNT_ERROR;
    }

    struct { char bsd[64]; int depth; } targets[32];
    size_t target_count = 0;
    bool enumeration_error = false;
    for (int attempt = 0; attempt < 3; ++attempt) {
        target_count = 0;
        enumeration_error = false;
        io_service_t media = IO_OBJECT_NULL;
        while ((media = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
            bool ancestor_error = false;
            uint32_t ancestor_loc = usb_iokit_ancestor_location_checked(media, &ancestor_error);
            if (ancestor_error) {
                enumeration_error = true;
            } else if (ancestor_loc == location) {
                if (target_count >= 32) {
                    enumeration_error = true;
                } else {
                    CFTypeRef bsd_ref = IORegistryEntryCreateCFProperty(media, CFSTR(kIOBSDNameKey), kCFAllocatorDefault, 0);
                    char bsd[64] = {0};
                    if (!bsd_ref || CFGetTypeID(bsd_ref) != CFStringGetTypeID() ||
                        !CFStringGetCString((CFStringRef)bsd_ref, bsd, sizeof(bsd), kCFStringEncodingUTF8) || !bsd[0]) {
                        enumeration_error = true;
                    } else {
                        snprintf(targets[target_count].bsd, sizeof(targets[target_count].bsd), "%s", bsd);
                        targets[target_count].depth = usb_iokit_depth_to_usb(media);
                        target_count++;
                    }
                    if (bsd_ref) CFRelease(bsd_ref);
                }
            }
            IOObjectRelease(media);
        }
        if (IOIteratorIsValid(iterator)) break;
        if (attempt == 2) {
            enumeration_error = true;
        } else {
            IOIteratorReset(iterator);
        }
    }
    IOObjectRelease(iterator);
    if (enumeration_error) {
        if (errbuf && errlen > 0) snprintf(errbuf, errlen, "Could not safely enumerate macOS volumes on this USB drive.");
        return USB_UNMOUNT_ERROR;
    }
    if (target_count == 0) return USB_UNMOUNT_OK;

    // Unmount deeper synthesized containers (e.g. APFS) before physical whole disks.
    for (size_t i = 0; i < target_count; ++i) {
        for (size_t j = i + 1; j < target_count; ++j) {
            if (targets[j].depth > targets[i].depth) {
                typeof(targets[0]) tmp = targets[i];
                targets[i] = targets[j];
                targets[j] = tmp;
            }
        }
    }

    int overall = USB_UNMOUNT_OK;
    for (size_t i = 0; i < target_count && overall == USB_UNMOUNT_OK; ++i) {
        if (stop_flag && *stop_flag) {
            overall = USB_UNMOUNT_ERROR;
            break;
        }
        DASessionRef session = DASessionCreate(kCFAllocatorDefault);
        dispatch_queue_t queue = dispatch_queue_create("dev.tryomarchy.usb.unmount", DISPATCH_QUEUE_SERIAL);
        if (!session || !queue) {
            if (session) CFRelease(session);
            if (queue) dispatch_release(queue);
            if (errbuf && errlen > 0) snprintf(errbuf, errlen, "Could not start DiskArbitration session to unmount %s.", targets[i].bsd);
            return USB_UNMOUNT_ERROR;
        }
        DASessionSetDispatchQueue(session, queue);
        DADiskRef disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, targets[i].bsd);
        if (!disk) {
            DASessionSetDispatchQueue(session, NULL);
            dispatch_sync(queue, ^{});
            CFRelease(session);
            dispatch_release(queue);
            if (errbuf && errlen > 0) snprintf(errbuf, errlen, "Could not inspect volume %s before attaching this USB drive.", targets[i].bsd);
            return USB_UNMOUNT_ERROR;
        }

        struct usb_unmount_ctx ctx;
        memset(&ctx, 0, sizeof(ctx));
        ctx.sem = dispatch_semaphore_create(0);
        ctx.result = USB_UNMOUNT_ERROR;
        // Unmount whole disk without Eject so macOS does not send SCSI STOP.
        DADiskUnmount(disk, kDADiskUnmountOptionWhole, usb_unmount_callback, &ctx);
        bool completed = false;
        bool interrupted = false;
        for (int slice = 0; slice < 100; ++slice) {
            if (dispatch_semaphore_wait(ctx.sem, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)) == 0) {
                completed = true;
                break;
            }
            if (stop_flag && *stop_flag) {
                interrupted = true;
                break;
            }
        }
        // Unschedule and drain queue before destroying stack-allocated ctx.
        DASessionSetDispatchQueue(session, NULL);
        dispatch_sync(queue, ^{});
        // Treat an interrupted or timed-out unmount as potentially completed so
        // the caller performs idempotent remount rollback before exiting.
        if ((ctx.unmounted_any || interrupted || !completed) && out_unmounted_any) {
            *out_unmounted_any = true;
        }
        if (interrupted) {
            overall = USB_UNMOUNT_ERROR;
        } else if (!completed) {
            overall = USB_UNMOUNT_BUSY;
            if (errbuf && errlen > 0) {
                snprintf(errbuf, errlen, "Timed out unmounting %s on macOS. Close apps using the drive and try again.", targets[i].bsd);
            }
        } else if (ctx.result != USB_UNMOUNT_OK) {
            overall = ctx.result;
            if (errbuf && errlen > 0) {
                if (ctx.volume[0]) {
                    snprintf(errbuf, errlen, "Close files or apps using \"%s\" on your Mac, then try again.", ctx.volume);
                } else {
                    snprintf(errbuf, errlen, "Close files or apps using this drive on your Mac, then try again.");
                }
            }
        }
        dispatch_release(ctx.sem);
        CFRelease(disk);
        CFRelease(session);
        dispatch_release(queue);
    }

    return overall;
}

static inline void usb_remount_device_volumes(uint32_t location) {
    CFMutableDictionaryRef matching = IOServiceMatching("IOMedia");
    if (!matching) return;
    CFDictionarySetValue(matching, CFSTR(kIOMediaWholeKey), kCFBooleanTrue);
    io_iterator_t iterator = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) != KERN_SUCCESS) return;
    DASessionRef session = DASessionCreate(kCFAllocatorDefault);
    if (!session) {
        IOObjectRelease(iterator);
        return;
    }
    io_service_t media = IO_OBJECT_NULL;
    while ((media = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        if (usb_iokit_ancestor_location(media) == location) {
            CFTypeRef bsd_ref = IORegistryEntryCreateCFProperty(media, CFSTR(kIOBSDNameKey), kCFAllocatorDefault, 0);
            if (bsd_ref && CFGetTypeID(bsd_ref) == CFStringGetTypeID()) {
                char bsd[64] = {0};
                if (CFStringGetCString((CFStringRef)bsd_ref, bsd, sizeof(bsd), kCFStringEncodingUTF8) && bsd[0]) {
                    DADiskRef disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd);
                    if (disk) {
                        DADiskMount(disk, NULL, kDADiskMountOptionWhole, NULL, NULL);
                        CFRelease(disk);
                    }
                }
            }
            if (bsd_ref) CFRelease(bsd_ref);
        }
        IOObjectRelease(media);
    }
    CFRelease(session);
    IOObjectRelease(iterator);
}

#endif
#endif
