#define USB_SAFETY_NO_FRAMEWORKS 1
#include "usb-safety.h"
#include "usb-removal.h"
#include <assert.h>
#include <sys/stat.h>
#include <unistd.h>

static void sha256_hex(const char *data, size_t len, char out[65]) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data, (CC_LONG)len, digest);
    for (size_t i = 0; i < sizeof(digest); ++i) sprintf(out + 2 * i, "%02x", digest[i]);
}

static void test_removal_reservation(void) {
    int reader = -1;
    xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
    assert(!usb_reserve_removal(&reader, false, request));
    int ends[2];
    assert(pipe(ends) == 0);
    xpc_dictionary_set_fd(request, "removal_pipe", ends[0]);
    close(ends[0]);
    assert(!usb_reserve_removal(&reader, true, request));
    assert(!usb_removal_pending(&reader));
    assert(usb_reserve_removal(&reader, false, request));
    assert(!usb_reserve_removal(&reader, false, request));
    xpc_release(request);
    assert(usb_removal_pending(&reader));
    close(ends[1]);
    assert(!usb_removal_pending(&reader));
    assert(reader == -1);
}

int main(void) {
    test_removal_reservation();
    uint8_t bus = 99;
    uint8_t ports[6] = {0};
    size_t count = 0;

    assert(usb_location_decode(0x01100000, &bus, ports, &count));
    assert(bus == 1 && count == 1 && ports[0] == 1);

    assert(usb_location_decode(0x00240000, &bus, ports, &count));
    assert(bus == 0 && count == 2 && ports[0] == 2 && ports[1] == 4);

    assert(usb_location_decode(0x02123456, &bus, ports, &count));
    assert(bus == 2 && count == 6 && ports[0] == 1 && ports[5] == 6);

    assert(!usb_location_decode(0x00000000, &bus, ports, &count));
    assert(!usb_location_decode(0x01000000, &bus, ports, &count));
    assert(!usb_location_decode(0x01100001, &bus, ports, &count));
    assert(!usb_location_decode(0x01020000, &bus, ports, &count));

    assert(usb_validate_device_ids(0x0bda, 0x2838, 0x01100000));
    assert(!usb_validate_device_ids(0x10000, 0x2838, 0x01100000));
    assert(!usb_validate_device_ids(0x0bda, 0x10000, 0x01100000));
    assert(!usb_validate_device_ids(0x0bda, 0x2838, 0x01000000));

    assert(usb_safety_check_properties(0, false, false, 0x01100000, 0x02100000, 0x03100000) == USB_SAFETY_OK);
    assert(usb_safety_check_properties(9, false, false, 0x01100000, 0, 0) == USB_SAFETY_HUB);
    assert(usb_safety_check_properties(0, true, false, 0x01100000, 0, 0) == USB_SAFETY_BUILT_IN);
    assert(usb_safety_check_properties(0, false, true, 0x01100000, 0, 0) == USB_SAFETY_NON_REMOVABLE);
    assert(usb_safety_check_properties(0, false, false, 0x02100000, 0x02100000, 0) == USB_SAFETY_BOOT_DISK);
    assert(usb_safety_check_properties(0, false, false, 0x03100000, 0, 0x03100000) == USB_SAFETY_VM_DISK);
    uint32_t multi_vm[2] = {0x02100000, 0x04100000};
    assert(usb_safety_check_properties_multi(0, false, false, 0x04100000, NULL, 0, multi_vm, 2) == USB_SAFETY_VM_DISK);
    assert(usb_safety_check_properties_multi(0, false, false, 0x05100000, NULL, 0, multi_vm, 2) == USB_SAFETY_OK);

    assert(usb_valid_serial_string("ABC12345"));
    assert(usb_valid_serial_string("caf\xc3\xa9-123"));
    assert(usb_valid_serial_string("\xc3\x89\xc3\xa9"));
    assert(!usb_valid_serial_string("\xc3\xa9"));
    assert(!usb_valid_serial_string("\xc3\xa9\xc3\xa9"));
    assert(!usb_valid_serial_string("00000000"));
    assert(!usb_valid_serial_string("None"));
    assert(!usb_valid_serial_string("bad\nserial"));
    assert(usb_serial_matches_spec("ABC12345", "hex:4142433132333435"));
    assert(usb_serial_matches_spec("caf\xc3\xa9-123", "hex:636166c3a92d313233"));
    assert(!usb_serial_matches_spec("XYZ99999", "hex:4142433132333435"));
    assert(!usb_serial_matches_spec("", "hex:4142433132333435"));
    assert(usb_serial_matches_spec("", "none"));
    assert(usb_serial_matches_spec("00000000", "none"));
    assert(!usb_serial_matches_spec("ABC12345", "none"));

    struct usb_mounted_volumes vols;
    memset(&vols, 0, sizeof(vols));
    assert(!usb_mounted_volumes_any_unmounted(&vols));
    assert(usb_mounted_volumes_add(&vols, "disk5s1", "Data", 1001, 0x01100000, 4));
    assert(usb_mounted_volumes_add(&vols, "disk6s1", "APFS Vol", 1002, 0x01100000, 7));
    assert(usb_mounted_volumes_add(&vols, "disk5s1", "", 1001, 0x01100000, 4));
    assert(!usb_mounted_volumes_add(&vols, "disk5s1", "Replaced", 9999, 0x01100000, 4));
    assert(vols.count == 2);
    usb_mounted_volumes_sort_deepest_first(&vols);
    assert(strcmp(vols.items[0].bsd, "disk6s1") == 0);
    assert(strcmp(vols.items[1].bsd, "disk5s1") == 0);
    vols.items[0].unmounted = true;
    assert(usb_mounted_volumes_any_unmounted(&vols));

    char remount_err[256] = {0};
    usb_append_remount_failure(remount_err, sizeof(remount_err), "APFS Vol", "timed out");
    usb_append_remount_failure(remount_err, sizeof(remount_err), "Data", "mount refused");
    assert(strstr(remount_err, "Could not remount APFS Vol on macOS (timed out)") != NULL);
    assert(strstr(remount_err, "; Data (mount refused)") != NULL);

    char dir[] = "/private/tmp/omarchy-usb-safety.XXXXXX";
    assert(mkdtemp(dir) != NULL);
    char usbdir[PATH_MAX], payload[PATH_MAX];
    snprintf(usbdir, sizeof(usbdir), "%s/usb", dir);
    assert(mkdir(usbdir, 0700) == 0);
    snprintf(payload, sizeof(payload), "%s/omarchy-usb-server", usbdir);
    FILE *f = fopen(payload, "wb");
    assert(f != NULL);
    const char *body = "test-usb-server-binary";
    assert(fwrite(body, 1, strlen(body), f) == strlen(body));
    fclose(f);

    char digest[65];
    sha256_hex(body, strlen(body), digest);
    assert(usb_matches_payload(dir, "omarchy-usb-server", digest));
    digest[0] = (digest[0] == 'a') ? 'b' : 'a';
    assert(!usb_matches_payload(dir, "omarchy-usb-server", digest));
    assert(!usb_matches_payload(dir, "missing", digest));

    unlink(payload);
    rmdir(usbdir);
    rmdir(dir);
    return 0;
}
