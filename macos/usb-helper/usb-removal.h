#ifndef OMARCHY_USB_REMOVAL_H
#define OMARCHY_USB_REMOVAL_H

#include <fcntl.h>
#include <poll.h>
#include <stdbool.h>
#include <sys/stat.h>
#include <unistd.h>
#include <xpc/xpc.h>

// The app owns the only writer until unregister finishes or is cancelled.
// The short-lived XPC client passes the read end to the daemon.
static inline bool usb_removal_pending(int *reader) {
    if (*reader < 0) return false;
    struct pollfd fd = { .fd = *reader, .events = POLLIN };
    if (poll(&fd, 1, 0) <= 0 || !(fd.revents & POLLHUP)) return true;
    close(*reader);
    *reader = -1;
    return false;
}

static inline bool usb_reserve_removal(int *reader, bool active, xpc_object_t request) {
    if (active || usb_removal_pending(reader)) return false;
    int fd = xpc_dictionary_dup_fd(request, "removal_pipe");
    if (fd < 0) return false;
    struct stat info;
    if (fstat(fd, &info) || !S_ISFIFO(info.st_mode) || (fcntl(fd, F_GETFL) & O_ACCMODE) != O_RDONLY) {
        close(fd);
        return false;
    }
    *reader = fd;
    return usb_removal_pending(reader);
}

#endif
