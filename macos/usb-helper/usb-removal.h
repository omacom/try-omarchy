#ifndef OMARCHY_USB_REMOVAL_H
#define OMARCHY_USB_REMOVAL_H

#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

static inline int usb_open_session_lock(const char *path) {
    int fd = open(path, O_RDONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0644);
    if (fd < 0) return -1;
    struct stat info;
    if (fstat(fd, &info) || !S_ISREG(info.st_mode) || info.st_uid != geteuid() ||
        info.st_nlink != 1 || (info.st_mode & 0022) || fchmod(fd, 0644)) {
        close(fd);
        return -1;
    }
    return fd;
}

static inline int usb_acquire_session_lock(const char *path) {
    int fd = usb_open_session_lock(path);
    if (fd < 0) return -1;
    // The server inherits this lock above its QEMU and status descriptors (3 and 4).
    // Only its exit releases the lock, even if the daemon exits first.
    int inherited = flock(fd, LOCK_EX | LOCK_NB) == 0 ? fcntl(fd, F_DUPFD, 5) : -1;
    close(fd);
    return inherited;
}

#endif
