# Shared-folder safety

Each enabled Mac folder mounts over `virtiofs` through QEMU's in-process `virtio-fs-pci` device. Older app releases that export only `virtio-9p-pci` fall back to 9p with `cache=readahead`, avoiding the 9p/netfs writeback corruption path in [issue #281](https://github.com/omacom/try-omarchy/issues/281).

## Host containment and caching

Every host operation runs inside QEMU as the Mac user and operates strictly via `dirfd`-relative `*at()` calls with `O_NOFOLLOW` and `AT_SYMLINK_NOFOLLOW` rooted at the shared folder descriptor. Cached and open directory descriptors are re-verified against the live root path on Darwin so subdirectories moved outside the shared folder immediately become unreachable (`-ESTALE`). Component names containing `/`, `.`, `..`, or embedded NUL bytes are rejected. Symlinks are stored and read verbatim so the guest kernel resolves them inside guest space. `user.*` extended attributes pass through to macOS, matching the 9p fallback.

The `virtio-fs` backend writes through to macOS immediately on `write()` (avoiding writeback dirty windows), caches positive entries and attributes for `1 s`, never caches negative lookups or directory listings so newly created Mac files appear immediately, returns `-ESTALE` when a host atomic replacement changes a path's underlying inode, enables `FUSE_AUTO_INVAL_DATA` so even already-open descriptors drop stale cached pages when macOS changes a file's modification time, and clears `FOPEN_KEEP_CACHE` on `open()` whenever the host file changed since the guest last opened it. Non-cached guest `O_APPEND` writes append at the true host EOF via `writev()` so they never overwrite concurrent macOS appends, though concurrent cached readers may observe stale guest offsets until the 1 s attribute cache refreshes (FUSE `WRITE` replies cannot carry a revised offset). Writable `MAP_SHARED` mappings and guest-only SQLite WAL work on `virtiofs`. File locks stay guest-local (macOS lacks OFD byte-range locks) and shared memory (`-shm`) is not coherent across the VM boundary, so macOS and Omarchy must not concurrently access the same SQLite database or lock-coordinated files.

## 9p fallback background

[Issue #281](https://github.com/omacom/try-omarchy/issues/281) reported zero-length metadata and NUL-filled reads over host files on affected kernels with 9p `cache=mmap` (`0x5`, which includes `CACHE_WRITEBACK`). When running against an older app that only exports `virtio-9p-pci`, `omarchy-native-mac-share` mounts with `cache=readahead` (`0x1`) and never retries with `cache=mmap`.

## How shares are mounted

`omarchy-native-mac-share.service` from the `try-omarchy` package mounts each enabled share before the display manager starts. The first uses tag `mac` and mount point `/mnt/mac`:

```sh
mount -t virtiofs mac /mnt/mac
```

If no `virtiofs` device is present (or if mounting `virtiofs` fails), it falls back to:

```sh
mount -t 9p -o trans=virtio,version=9p2000.L,msize=1048576,cache=readahead mac /mnt/mac
```

Additional enabled folders use tags `mac-1`, `mac-2`, and so on, mounted at `/mnt/mac-1`, `/mnt/mac-2`, and so on. Indices follow the enabled selection and can change when folders are disabled, removed or reordered. Older guest packages mount only the first share.

The launcher allows up to eight enabled folders. Each one consumes a `virtio-fs-pci` device and a `virtio-9p-pci` fallback device, so this keeps the selection within the VM's PCI device budget.

A user unit, `omarchy-native-mac-share-link.service`, links each `~/<folder name>` to its mount point at login. Names travel in the `tryomarchy.host` credential as `omarchy.shared_folder_name=<base64url>` for the first folder and `omarchy.shared_folder_N=<base64url>` for the others.

Before creating links, the unit removes home-folder links pointing at the managed mount points, so a changed index cannot leave a name pointing at a different share. It preserves other files and links. An empty XDG folder can be replaced by its share link and is restored when that link is removed. When the requested name is occupied, the first share tries `~/Mac` and additional shares try `~/Mac-N`. If the fallback name is also occupied, the mount remains accessible under `/mnt` without a home-folder link.

Verify in an Omarchy terminal:

```sh
findmnt -n -o SOURCE,TARGET,FSTYPE,OPTIONS /mnt/mac
findmnt -n -o SOURCE,TARGET,FSTYPE,OPTIONS /mnt/mac-1
systemctl status omarchy-native-mac-share.service --no-pager
```

Disabling individual folders or turning off the **Shared Folders** switch applies to the next launch. Close applications using the share and shut down Linux cleanly first. An app update does not change a busy mounted share.
