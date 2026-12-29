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
#include <time.h>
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
    USB_MAX_MOUNTED_VOLUMES = 64,
};

struct usb_mounted_volume {
    char bsd[64];
    char name[128];
    uint64_t registry_id;
    uint32_t usb_location;
    int depth;
    bool unmounted;
};

struct usb_mounted_volumes {
    struct usb_mounted_volume items[USB_MAX_MOUNTED_VOLUMES];
    size_t count;
};

static inline bool usb_mounted_volumes_add(
    struct usb_mounted_volumes *list,
    const char *bsd,
    const char *name,
    uint64_t registry_id,
    uint32_t usb_location,
    int depth
) {
    if (!list || !bsd || !*bsd || registry_id == 0 || usb_location == 0) return false;
    for (size_t i = 0; i < list->count; ++i) {
        if (strcmp(list->items[i].bsd, bsd) == 0) {
            if (list->items[i].registry_id != registry_id) return false;
            if (depth > list->items[i].depth) list->items[i].depth = depth;
            if (!list->items[i].name[0] && name && *name) {
                snprintf(list->items[i].name, sizeof(list->items[i].name), "%s", name);
            }
            return true;
        }
    }
    if (list->count >= USB_MAX_MOUNTED_VOLUMES) return false;
    struct usb_mounted_volume *item = &list->items[list->count++];
    memset(item, 0, sizeof(*item));
    snprintf(item->bsd, sizeof(item->bsd), "%s", bsd);
    if (name && *name) snprintf(item->name, sizeof(item->name), "%s", name);
    item->registry_id = registry_id;
    item->usb_location = usb_location;
    item->depth = depth;
    item->unmounted = false;
    return true;
}

static inline void usb_mounted_volumes_sort_deepest_first(struct usb_mounted_volumes *list) {
    if (!list) return;
    for (size_t i = 0; i < list->count; ++i) {
        for (size_t j = i + 1; j < list->count; ++j) {
            bool deeper = list->items[j].depth > list->items[i].depth;
            bool same_depth_longer = list->items[j].depth == list->items[i].depth &&
                strlen(list->items[j].bsd) > strlen(list->items[i].bsd);
            if (deeper || same_depth_longer) {
                struct usb_mounted_volume tmp = list->items[i];
                list->items[i] = list->items[j];
                list->items[j] = tmp;
            }
        }
    }
}

static inline bool usb_mounted_volumes_any_unmounted(const struct usb_mounted_volumes *list) {
    if (!list) return false;
    for (size_t i = 0; i < list->count; ++i) {
        if (list->items[i].unmounted) return true;
    }
    return false;
}

static inline void usb_append_remount_failure(
    char *errbuf,
    size_t errlen,
    const char *label,
    const char *reason
) {
    if (!errbuf || errlen == 0 || !label || !*label) return;
    size_t used = strlen(errbuf);
    if (used >= errlen - 1) return;
    if (used == 0) {
        snprintf(errbuf, errlen, "Could not remount %s on macOS (%s)", label, reason ? reason : "failed");
    } else {
        snprintf(errbuf + used, errlen - used, "; %s (%s)", label, reason ? reason : "failed");
    }
}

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

static inline bool usb_is_ascii_space(unsigned char c) {
    return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\v' || c == '\f';
}

// Decode next UTF-8 scalar, returning byte length (0 on invalid UTF-8).
static inline size_t usb_utf8_next(const unsigned char *s, size_t remaining, uint32_t *out_scalar) {
    if (remaining == 0) return 0;
    unsigned char b0 = s[0];
    if (b0 < 0x80) {
        *out_scalar = b0;
        return 1;
    }
    if ((b0 & 0xE0) == 0xC0 && remaining >= 2 && (s[1] & 0xC0) == 0x80) {
        uint32_t cp = ((uint32_t)(b0 & 0x1F) << 6) | (uint32_t)(s[1] & 0x3F);
        if (cp < 0x80) return 0;
        *out_scalar = cp;
        return 2;
    }
    if ((b0 & 0xF0) == 0xE0 && remaining >= 3 && (s[1] & 0xC0) == 0x80 && (s[2] & 0xC0) == 0x80) {
        uint32_t cp = ((uint32_t)(b0 & 0x0F) << 12) | ((uint32_t)(s[1] & 0x3F) << 6) | (uint32_t)(s[2] & 0x3F);
        if (cp < 0x800 || (cp >= 0xD800 && cp <= 0xDFFF)) return 0;
        *out_scalar = cp;
        return 3;
    }
    if ((b0 & 0xF8) == 0xF0 && remaining >= 4 &&
        (s[1] & 0xC0) == 0x80 && (s[2] & 0xC0) == 0x80 && (s[3] & 0xC0) == 0x80) {
        uint32_t cp = ((uint32_t)(b0 & 0x07) << 18) | ((uint32_t)(s[1] & 0x3F) << 12) |
            ((uint32_t)(s[2] & 0x3F) << 6) | (uint32_t)(s[3] & 0x3F);
        if (cp < 0x10000 || cp > 0x10FFFF) return 0;
        *out_scalar = cp;
        return 4;
    }
    return 0;
}

static inline uint32_t usb_ascii_lower_scalar(uint32_t cp) {
    return (cp >= 'A' && cp <= 'Z') ? (cp + 32) : cp;
}

// Mirrors USBDeviceIdentity.validSerial in Swift identically: ASCII whitespace trim,
// 1..128 UTF-8 bytes, no ASCII control characters, >= 2 distinct Unicode scalars
// (ASCII case-folded), and not a known placeholder string.
static inline bool usb_valid_serial_string(const char *raw) {
    if (!raw) return false;
    while (*raw && usb_is_ascii_space((unsigned char)*raw)) raw++;
    size_t len = strlen(raw);
    while (len > 0 && usb_is_ascii_space((unsigned char)raw[len - 1])) len--;
    if (len == 0 || len > 128) return false;

    size_t pos = 0;
    size_t scalar_count = 0;
    uint32_t first_folded = 0;
    bool all_same = true;
    char ascii_lower[129];
    bool all_ascii = true;

    while (pos < len) {
        uint32_t cp = 0;
        size_t step = usb_utf8_next((const unsigned char *)raw + pos, len - pos, &cp);
        if (step == 0) return false;
        if (cp < 0x20 || cp == 0x7F) return false;
        uint32_t folded = usb_ascii_lower_scalar(cp);
        if (scalar_count == 0) first_folded = folded;
        else if (folded != first_folded) all_same = false;
        if (cp < 0x80) ascii_lower[pos] = (char)folded;
        else all_ascii = false;
        scalar_count++;
        pos += step;
    }
    if (scalar_count <= 1 || all_same) return false;
    if (all_ascii) {
        ascii_lower[len] = '\0';
        static const char *const placeholders[] = {
            "none", "n/a", "na", "unknown", "default", "serial", "null", "uninitialized", "placeholder", NULL
        };
        for (size_t i = 0; placeholders[i]; ++i) {
            if (strcmp(ascii_lower, placeholders[i]) == 0) return false;
        }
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
        while (*p && usb_is_ascii_space((unsigned char)*p)) p++;
        size_t len = strlen(p);
        while (len > 0 && usb_is_ascii_space((unsigned char)p[len - 1])) len--;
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

static inline bool usb_locations_contain(const uint32_t *locs, size_t count, uint32_t target) {
    if (!locs || target == 0) return false;
    for (size_t i = 0; i < count; ++i) {
        if (locs[i] == target) return true;
    }
    return false;
}

static inline int usb_safety_check_properties_multi(
    int device_class,
    bool built_in,
    bool non_removable,
    uint32_t location,
    const uint32_t *boot_disk_locations,
    size_t boot_disk_count,
    const uint32_t *vm_disk_locations,
    size_t vm_disk_count
) {
    if (device_class == 9) return USB_SAFETY_HUB;
    if (built_in) return USB_SAFETY_BUILT_IN;
    if (non_removable) return USB_SAFETY_NON_REMOVABLE;
    if (usb_locations_contain(boot_disk_locations, boot_disk_count, location)) return USB_SAFETY_BOOT_DISK;
    if (usb_locations_contain(vm_disk_locations, vm_disk_count, location)) return USB_SAFETY_VM_DISK;
    return USB_SAFETY_OK;
}

static inline int usb_safety_check_properties(
    int device_class,
    bool built_in,
    bool non_removable,
    uint32_t location,
    uint32_t boot_disk_location,
    uint32_t vm_disk_location
) {
    return usb_safety_check_properties_multi(
        device_class,
        built_in,
        non_removable,
        location,
        &boot_disk_location,
        boot_disk_location ? 1 : 0,
        &vm_disk_location,
        vm_disk_location ? 1 : 0
    );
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

// Walk ALL parents in kIOServicePlane (BFS) so multi-store APFS containers
// link to every physical USB disk backing them. Returns false on traversal error.
static inline bool usb_iokit_collect_usb_ancestors(
    io_registry_entry_t entry,
    uint32_t *out_locs,
    size_t max_locs,
    size_t *out_count,
    int *out_max_depth
) {
    if (out_count) *out_count = 0;
    if (out_max_depth) *out_max_depth = -1;
    io_registry_entry_t root_entry = IORegistryGetRootEntry(kIOMainPortDefault);
    if (root_entry == IO_OBJECT_NULL) return false;

    enum { QUEUE_CAP = 256 };
    struct { io_registry_entry_t node; int depth; } queue[QUEUE_CAP];
    uint64_t visited[QUEUE_CAP];
    size_t q_head = 0, q_tail = 0, visited_count = 0;
    size_t loc_count = 0;
    int max_depth = -1;
    bool ok = true;

    IOObjectRetain(entry);
    queue[q_tail].node = entry;
    queue[q_tail].depth = 0;
    q_tail++;
    uint64_t start_id = 0;
    if (IORegistryEntryGetRegistryEntryID(entry, &start_id) == KERN_SUCCESS) {
        visited[visited_count++] = start_id;
    }

    while (q_head < q_tail && ok) {
        io_registry_entry_t current = queue[q_head].node;
        int depth = queue[q_head].depth;
        q_head++;

        if (IOObjectConformsTo(current, "IOUSBHostDevice")) {
            uint32_t loc = 0;
            CFTypeRef prop = IORegistryEntryCreateCFProperty(current, CFSTR("locationID"), kCFAllocatorDefault, 0);
            if (prop && CFGetTypeID(prop) == CFNumberGetTypeID()) {
                int64_t num = 0;
                if (CFNumberGetValue((CFNumberRef)prop, kCFNumberSInt64Type, &num) && num > 0 && num <= (int64_t)UINT32_MAX) {
                    loc = (uint32_t)num;
                }
            }
            if (prop) CFRelease(prop);
            IOObjectRelease(current);
            if (loc == 0) {
                ok = false;
                break;
            }
            if (depth > max_depth) max_depth = depth;
            if (!usb_locations_contain(out_locs, loc_count, loc)) {
                if (loc_count >= max_locs) {
                    ok = false;
                    break;
                }
                out_locs[loc_count++] = loc;
            }
            continue;
        }

        if (IOObjectIsEqualTo(current, root_entry)) {
            IOObjectRelease(current);
            continue;
        }
        if (depth >= 64) {
            IOObjectRelease(current);
            ok = false;
            break;
        }

        io_iterator_t parents = IO_OBJECT_NULL;
        kern_return_t kr = IORegistryEntryGetParentIterator(current, kIOServicePlane, &parents);
        IOObjectRelease(current);
        if (kr != KERN_SUCCESS || parents == IO_OBJECT_NULL) {
            ok = false;
            break;
        }
        bool saw_parent = false;
        io_registry_entry_t parent = IO_OBJECT_NULL;
        while ((parent = IOIteratorNext(parents)) != IO_OBJECT_NULL) {
            saw_parent = true;
            uint64_t pid = 0;
            bool seen = false;
            if (IORegistryEntryGetRegistryEntryID(parent, &pid) == KERN_SUCCESS) {
                for (size_t i = 0; i < visited_count; ++i) {
                    if (visited[i] == pid) { seen = true; break; }
                }
            }
            if (seen) {
                IOObjectRelease(parent);
                continue;
            }
            if (q_tail >= QUEUE_CAP || visited_count >= QUEUE_CAP) {
                IOObjectRelease(parent);
                ok = false;
                break;
            }
            if (pid != 0) visited[visited_count++] = pid;
            queue[q_tail].node = parent;
            queue[q_tail].depth = depth + 1;
            q_tail++;
        }
        if (!IOIteratorIsValid(parents) || !saw_parent) ok = false;
        IOObjectRelease(parents);
    }

    while (q_head < q_tail) {
        IOObjectRelease(queue[q_head++].node);
    }
    IOObjectRelease(root_entry);
    if (ok) {
        if (out_count) *out_count = loc_count;
        if (out_max_depth) *out_max_depth = max_depth;
    }
    return ok;
}

// Fail-closed lookup of every USB device backing `path`. Returns true on definitive
// determination (0 locations for confirmed non-USB volumes like internal NVMe or
// network mounts; >=1 for USB-backed volumes), or false on any lookup error.
static inline bool usb_iokit_backing_locations_for_path(
    const char *path,
    uint32_t *out_locs,
    size_t max_locs,
    size_t *out_count
) {
    if (out_count) *out_count = 0;
    if (!path || !*path) return false;
    struct statfs fs;
    if (statfs(path, &fs) != 0) return false;
    const char *bsd = fs.f_mntfromname;
    if (strncmp(bsd, "/dev/", 5) != 0) {
        // Non-block filesystems (devfs, autofs, smbfs, etc.) have no USB block disk.
        return true;
    }
    bsd += 5;
    if (!*bsd) return false;
    DASessionRef session = DASessionCreate(kCFAllocatorDefault);
    if (!session) return false;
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
    bool ok = false;
    if (disk) {
        io_service_t media = DADiskCopyIOMedia(disk);
        if (media != IO_OBJECT_NULL) {
            ok = usb_iokit_collect_usb_ancestors(media, out_locs, max_locs, out_count, NULL);
            IOObjectRelease(media);
        }
        CFRelease(disk);
    }
    CFRelease(session);
    return ok;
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
                if (out_non_removable) *out_non_removable = usb_cf_truthy(props, CFSTR("non-removable")) ||
                    usb_cf_truthy(props, CFSTR("NonRemovable"));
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
            // A whole-disk unmount may have unmounted other partitions before one dissented.
            ctx->unmounted_any = true;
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

struct usb_mount_ctx {
    dispatch_semaphore_t sem;
    bool refused;
    DAReturn status;
};

static inline void usb_mount_callback(DADiskRef disk, DADissenterRef dissenter, void *context) {
    (void)disk;
    struct usb_mount_ctx *ctx = (struct usb_mount_ctx *)context;
    if (dissenter) {
        ctx->refused = true;
        ctx->status = DADissenterGetStatus(dissenter);
    }
    dispatch_semaphore_signal(ctx->sem);
}

static inline bool usb_disk_is_mounted(DADiskRef disk) {
    if (!disk) return false;
    CFDictionaryRef desc = DADiskCopyDescription(disk);
    if (!desc) return false;
    bool mounted = CFDictionaryGetValue(desc, kDADiskDescriptionVolumePathKey) != NULL;
    CFRelease(desc);
    return mounted;
}

// Verify `disk` still resolves to the exact immutable IOMedia registry entry
// and USB ancestor recorded when snapshotting volumes, preventing operations
// on an unrelated replacement disk if macOS reuses a BSD name.
static inline bool usb_disk_matches_snapshot_media(
    DADiskRef disk,
    const struct usb_mounted_volume *item
) {
    if (!disk || !item || item->registry_id == 0 || item->usb_location == 0) return false;
    io_service_t media = DADiskCopyIOMedia(disk);
    if (media == IO_OBJECT_NULL) return false;
    uint64_t actual_id = 0;
    uint32_t locs[16] = {0};
    size_t loc_count = 0;
    bool matched = IORegistryEntryGetRegistryEntryID(media, &actual_id) == KERN_SUCCESS &&
        actual_id == item->registry_id &&
        usb_iokit_collect_usb_ancestors(media, locs, 16, &loc_count, NULL) &&
        usb_locations_contain(locs, loc_count, item->usb_location);
    IOObjectRelease(media);
    return matched;
}

static inline int64_t usb_monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

struct usb_mount_guard {
    DASessionRef session;
    dispatch_queue_t queue;
    uint32_t location;
    bool active;
};

static inline DADissenterRef usb_mount_approval_callback(DADiskRef disk, void *context) {
    const struct usb_mount_guard *guard = (const struct usb_mount_guard *)context;
    if (!disk || !guard || guard->location == 0) return NULL;
    io_service_t media = DADiskCopyIOMedia(disk);
    if (media == IO_OBJECT_NULL) return NULL;
    uint32_t locs[16] = {0};
    size_t loc_count = 0;
    bool block = !usb_iokit_collect_usb_ancestors(media, locs, 16, &loc_count, NULL) ||
        usb_locations_contain(locs, loc_count, guard->location);
    IOObjectRelease(media);
    if (!block) return NULL;
    return DADissenterCreate(
        kCFAllocatorDefault,
        kDAReturnBusy,
        CFSTR("USB device is attaching to Try Omarchy")
    );
}

static inline bool usb_mount_guard_start(struct usb_mount_guard *guard, uint32_t location) {
    if (!guard || location == 0) return false;
    memset(guard, 0, sizeof(*guard));
    guard->location = location;
    guard->session = DASessionCreate(kCFAllocatorDefault);
    guard->queue = dispatch_queue_create("dev.tryomarchy.usb.mount-guard", DISPATCH_QUEUE_SERIAL);
    if (!guard->session || !guard->queue) {
        if (guard->session) CFRelease(guard->session);
        if (guard->queue) dispatch_release(guard->queue);
        memset(guard, 0, sizeof(*guard));
        return false;
    }
    DARegisterDiskMountApprovalCallback(guard->session, NULL, usb_mount_approval_callback, guard);
    DASessionSetDispatchQueue(guard->session, guard->queue);
    guard->active = true;
    return true;
}

static inline void usb_mount_guard_stop(struct usb_mount_guard *guard) {
    if (!guard || !guard->active) return;
    DAUnregisterCallback(guard->session, (void *)usb_mount_approval_callback, guard);
    DASessionSetDispatchQueue(guard->session, NULL);
    dispatch_sync(guard->queue, ^{});
    CFRelease(guard->session);
    dispatch_release(guard->queue);
    memset(guard, 0, sizeof(*guard));
}

static inline bool usb_mounted_volumes_snapshot_current(
    uint32_t location,
    struct usb_mounted_volumes *out_current
) {
    memset(out_current, 0, sizeof(*out_current));
    CFMutableDictionaryRef matching = IOServiceMatching("IOMedia");
    if (!matching) return false;
    io_iterator_t iterator = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) != KERN_SUCCESS) {
        return false;
    }
    DASessionRef inspect_session = DASessionCreate(kCFAllocatorDefault);
    if (!inspect_session) {
        IOObjectRelease(iterator);
        return false;
    }

    bool enumeration_error = false;
    for (int attempt = 0; attempt < 3; ++attempt) {
        memset(out_current, 0, sizeof(*out_current));
        enumeration_error = false;
        io_service_t media = IO_OBJECT_NULL;
        while ((media = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
            uint32_t locs[16] = {0};
            size_t loc_count = 0;
            int depth = -1;
            if (!usb_iokit_collect_usb_ancestors(media, locs, 16, &loc_count, &depth)) {
                enumeration_error = true;
            } else if (usb_locations_contain(locs, loc_count, location)) {
                CFTypeRef bsd_ref = IORegistryEntryCreateCFProperty(media, CFSTR(kIOBSDNameKey), kCFAllocatorDefault, 0);
                if (bsd_ref) {
                    char bsd[64] = {0};
                    if (CFGetTypeID(bsd_ref) != CFStringGetTypeID() ||
                        !CFStringGetCString((CFStringRef)bsd_ref, bsd, sizeof(bsd), kCFStringEncodingUTF8) || !bsd[0]) {
                        enumeration_error = true;
                    } else {
                        DADiskRef disk = DADiskCreateFromBSDName(kCFAllocatorDefault, inspect_session, bsd);
                        if (!disk) {
                            enumeration_error = true;
                        } else {
                            CFDictionaryRef desc = DADiskCopyDescription(disk);
                            if (!desc) {
                                enumeration_error = true;
                            } else {
                                if (CFDictionaryGetValue(desc, kDADiskDescriptionVolumePathKey) != NULL) {
                                    uint64_t reg_id = 0;
                                    char vol_name[128] = {0};
                                    CFTypeRef name_ref = CFDictionaryGetValue(desc, kDADiskDescriptionVolumeNameKey);
                                    if (name_ref && CFGetTypeID(name_ref) == CFStringGetTypeID()) {
                                        (void)CFStringGetCString((CFStringRef)name_ref, vol_name, sizeof(vol_name), kCFStringEncodingUTF8);
                                    }
                                    if (IORegistryEntryGetRegistryEntryID(media, &reg_id) != KERN_SUCCESS ||
                                        !usb_mounted_volumes_add(out_current, bsd, vol_name, reg_id, location, depth)) {
                                        enumeration_error = true;
                                    }
                                }
                                CFRelease(desc);
                            }
                            CFRelease(disk);
                        }
                    }
                    CFRelease(bsd_ref);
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
    CFRelease(inspect_session);
    IOObjectRelease(iterator);
    return !enumeration_error;
}

static inline ssize_t usb_mounted_volumes_find_or_append(
    struct usb_mounted_volumes *snapshot,
    const struct usb_mounted_volume *item
) {
    for (size_t i = 0; i < snapshot->count; ++i) {
        if (snapshot->items[i].registry_id == item->registry_id &&
            snapshot->items[i].usb_location == item->usb_location) {
            return (ssize_t)i;
        }
    }
    if (!usb_mounted_volumes_add(snapshot, item->bsd, item->name, item->registry_id, item->usb_location, item->depth)) {
        return -1;
    }
    return (ssize_t)(snapshot->count - 1);
}

static inline int usb_unmount_device_volumes(
    uint32_t location,
    volatile sig_atomic_t *stop_flag,
    struct usb_mounted_volumes *snapshot,
    void (*progress_cb)(void *),
    void *progress_ctx,
    char *errbuf,
    size_t errlen
) {
    if (snapshot) memset(snapshot, 0, sizeof(*snapshot));
    if (errbuf && errlen > 0) errbuf[0] = '\0';
    if (!snapshot) {
        if (errbuf && errlen > 0) snprintf(errbuf, errlen, "Could not record mounted macOS volumes.");
        return USB_UNMOUNT_ERROR;
    }

    // Re-scan after unmounting (up to 3 passes) so any volume that finishes
    // auto-mounting right after plug-in is also cleanly unmounted before capture.
    for (int pass = 0; pass < 3; ++pass) {
        if (stop_flag && *stop_flag) return USB_UNMOUNT_ERROR;

        struct usb_mounted_volumes pass_volumes;
        if (!usb_mounted_volumes_snapshot_current(location, &pass_volumes)) {
            if (errbuf && errlen > 0) {
                snprintf(errbuf, errlen, "Could not safely enumerate macOS volumes on this USB drive.");
            }
            return USB_UNMOUNT_ERROR;
        }
        if (pass_volumes.count == 0) {
            return USB_UNMOUNT_OK;
        }
        if (pass == 2) {
            if (errbuf && errlen > 0) {
                snprintf(errbuf, errlen, "macOS mounted a volume on this USB drive while attaching. Try again.");
            }
            return USB_UNMOUNT_BUSY;
        }

        // Unmount deeper synthesized volumes (e.g. APFS) before shallower partitions.
        usb_mounted_volumes_sort_deepest_first(&pass_volumes);

        for (size_t i = 0; i < pass_volumes.count; ++i) {
            if (stop_flag && *stop_flag) {
                return USB_UNMOUNT_ERROR;
            }
            ssize_t snap_idx = usb_mounted_volumes_find_or_append(snapshot, &pass_volumes.items[i]);
            if (snap_idx < 0) {
                if (errbuf && errlen > 0) {
                    snprintf(errbuf, errlen, "Too many mounted macOS volumes on this USB drive.");
                }
                return USB_UNMOUNT_ERROR;
            }
            if (progress_cb) progress_cb(progress_ctx);

            DASessionRef session = DASessionCreate(kCFAllocatorDefault);
            dispatch_queue_t queue = dispatch_queue_create("dev.tryomarchy.usb.unmount", DISPATCH_QUEUE_SERIAL);
            if (!session || !queue) {
                if (session) CFRelease(session);
                if (queue) dispatch_release(queue);
                if (errbuf && errlen > 0) {
                    snprintf(errbuf, errlen, "Could not start DiskArbitration session to unmount %s.", pass_volumes.items[i].bsd);
                }
                return USB_UNMOUNT_ERROR;
            }
            DASessionSetDispatchQueue(session, queue);
            DADiskRef disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, pass_volumes.items[i].bsd);
            if (!disk || !usb_disk_matches_snapshot_media(disk, &pass_volumes.items[i])) {
                if (disk) CFRelease(disk);
                DASessionSetDispatchQueue(session, NULL);
                dispatch_sync(queue, ^{});
                CFRelease(session);
                dispatch_release(queue);
                if (errbuf && errlen > 0) {
                    snprintf(errbuf, errlen, "Volume %s changed before unmounting this USB drive.", pass_volumes.items[i].bsd);
                }
                return USB_UNMOUNT_ERROR;
            }

            struct usb_unmount_ctx ctx;
            memset(&ctx, 0, sizeof(ctx));
            ctx.sem = dispatch_semaphore_create(0);
            ctx.result = USB_UNMOUNT_ERROR;
            // Unmount only this previously-mounted volume without Eject so macOS does not power the drive down.
            DADiskUnmount(disk, kDADiskUnmountOptionDefault, usb_unmount_callback, &ctx);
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
            if (ctx.unmounted_any || interrupted || !completed) {
                snapshot->items[snap_idx].unmounted = true;
            }
            const char *label = pass_volumes.items[i].name[0]
                ? pass_volumes.items[i].name
                : (ctx.volume[0] ? ctx.volume : pass_volumes.items[i].bsd);
            int step_result = USB_UNMOUNT_OK;
            if (interrupted) {
                step_result = USB_UNMOUNT_ERROR;
            } else if (!completed) {
                step_result = USB_UNMOUNT_BUSY;
                if (errbuf && errlen > 0) {
                    snprintf(errbuf, errlen, "Timed out unmounting \"%s\" on macOS. Close apps using the drive and try again.", label);
                }
            } else if (ctx.result != USB_UNMOUNT_OK) {
                step_result = ctx.result;
                if (errbuf && errlen > 0) {
                    snprintf(errbuf, errlen, "Close files or apps using \"%s\" on your Mac, then try again.", label);
                }
            }
            dispatch_release(ctx.sem);
            CFRelease(disk);
            CFRelease(session);
            dispatch_release(queue);
            if (step_result != USB_UNMOUNT_OK) {
                return step_result;
            }
        }
    }

    return USB_UNMOUNT_OK;
}

static inline bool usb_remount_device_volumes(
    const struct usb_mounted_volumes *snapshot,
    void (*progress_cb)(void *),
    void *progress_ctx,
    char *errbuf,
    size_t errlen
) {
    if (errbuf && errlen > 0) errbuf[0] = '\0';
    if (!snapshot || snapshot->count == 0) return true;

    bool all_ok = true;
    int64_t total_deadline_ms = usb_monotonic_ms() + 12000;
    // Restore only volumes that were previously mounted and unmounted during attach,
    // iterating shallowest-first (reverse of unmount order) within a 12 s total cap.
    for (size_t idx = snapshot->count; idx-- > 0; ) {
        const struct usb_mounted_volume *item = &snapshot->items[idx];
        if (!item->unmounted) continue;
        if (progress_cb) progress_cb(progress_ctx);

        const char *label = item->name[0] ? item->name : item->bsd;
        int64_t remaining_ms = total_deadline_ms - usb_monotonic_ms();
        if (remaining_ms <= 0) {
            all_ok = false;
            usb_append_remount_failure(errbuf, errlen, label, "timed out");
            continue;
        }
        DASessionRef session = DASessionCreate(kCFAllocatorDefault);
        dispatch_queue_t queue = dispatch_queue_create("dev.tryomarchy.usb.remount", DISPATCH_QUEUE_SERIAL);
        if (!session || !queue) {
            if (session) CFRelease(session);
            if (queue) dispatch_release(queue);
            all_ok = false;
            usb_append_remount_failure(errbuf, errlen, label, "DiskArbitration unavailable");
            continue;
        }
        DASessionSetDispatchQueue(session, queue);
        DADiskRef disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, item->bsd);
        if (!disk || !usb_disk_matches_snapshot_media(disk, item)) {
            if (disk) CFRelease(disk);
            DASessionSetDispatchQueue(session, NULL);
            dispatch_sync(queue, ^{});
            CFRelease(session);
            dispatch_release(queue);
            all_ok = false;
            usb_append_remount_failure(errbuf, errlen, label, disk ? "drive changed before remount" : "volume not found");
            continue;
        }

        struct usb_mount_ctx ctx;
        memset(&ctx, 0, sizeof(ctx));
        ctx.sem = dispatch_semaphore_create(0);
        int64_t wait_ms = remaining_ms < 3000 ? remaining_ms : 3000;
        DADiskMount(disk, NULL, kDADiskMountOptionDefault, usb_mount_callback, &ctx);
        bool completed = dispatch_semaphore_wait(ctx.sem, dispatch_time(DISPATCH_TIME_NOW, wait_ms * NSEC_PER_MSEC)) == 0;
        DASessionSetDispatchQueue(session, NULL);
        dispatch_sync(queue, ^{});

        if (!completed) {
            if (!usb_disk_is_mounted(disk)) {
                all_ok = false;
                usb_append_remount_failure(errbuf, errlen, label, "timed out");
            }
        } else if (ctx.refused) {
            if (!usb_disk_is_mounted(disk)) {
                all_ok = false;
                usb_append_remount_failure(errbuf, errlen, label, "mount refused");
            }
        }
        dispatch_release(ctx.sem);
        CFRelease(disk);
        CFRelease(session);
        dispatch_release(queue);
    }

    return all_ok;
}

#endif
#endif
