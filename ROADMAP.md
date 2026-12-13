# LazyOS roadmap

LazyOS is a learning-focused x86-64 operating system.

For the current design and source layout, see
[Architecture](docs/architecture.md). For contribution practices, see
[Contributing](CONTRIBUTING.md).

## Existing foundation

These features have initial implementations. They still need regression testing
and do not imply complete Linux compatibility.

- [x] Limine boot, x86-64 interrupt handling, and kernel diagnostics.
- [x] Physical memory allocation, paging, and a kernel heap.
- [x] Task scheduling and isolated user address spaces.
- [x] Ext2 and ISO9660 reading, directory enumeration, and process working directories.
- [x] Userland shell, fork, execve, and waiting for a specific child.
- [x] Pipes, TTY input/output, Ctrl+C, and custom signal handlers.
- [x] Anonymous and private file-backed mmap, munmap, brk, and mprotect.
- [x] Initial musl interpreter and shared-library loading.
- [x] Raw disk images and optional VirtualBox VDI output.

## 1. Basic multi-user support

- [ ] Store process credentials: real/effective/saved UID and GID, supplementary
  groups, and umask; define inheritance across fork and exec.
- [ ] Implement identity queries and authorized credential changes.
- [ ] Enforce ownership and permission checks during directory traversal, file
  access, execution, and supported filesystem mutations.
- [ ] Restrict cross-process operations such as signal delivery by credentials.
- [ ] Add account/group files and start the normal shell as an unprivileged user.
- [ ] Add authenticated login separately, with protected password hashes and
  deliberate privilege dropping.

**Completion:** two users have independently enforced access rights, and an
unprivileged process cannot gain root credentials or modify another user's process.
Account selection alone does not count as authentication.

## 2. Writable filesystems and persistent data

- [ ] Implement file creation, writes, truncation, directory creation, rename,
  unlink, and ownership/mode changes with consistent error handling.
- [ ] Add symlink resolution and distinguish stat from lstat behavior.
- [ ] Define filesystem/cache synchronization, flush behavior, and disk-error recovery.
- [ ] Add mount management before expanding beyond the selected global filesystem.
- [ ] Test persistent changes across reboots and interruption of storage operations
  using disposable images.

**Completion:** basic file-management utilities work correctly, data survives a
normal reboot, and storage failures are handled without kernel panics.

## 3. Broader platform support

- [ ] Expand Intel/AMD, QEMU, VirtualBox, and physical-hardware boot coverage.
- [ ] Improve CPU feature detection and document minimum hardware requirements.
- [ ] Add clocks, time-related syscalls, and additional device drivers as required.
- [ ] Introduce XSAVE/XRSTOR and feature-aware state handling before enabling AVX.
- [ ] Design kernel synchronization and per-CPU state before adding SMP or user threads.

## Longer-term directions

- Copy-on-write fork and demand paging.
- Shared mappings and a more complete virtual-memory object model.
- Networking and sockets.
- Userland services, device discovery, and richer terminal or graphical interfaces.
- Add our own shared lib interperter.
- Multi-threading support and more complete scheduling policies. (right now we only run one a single thread)

Discuss larger changes before implementation. Prefer a small pull request with
clear ownership rules and acceptance tests over combining several new subsystems
at once. Update this roadmap when a milestone's behavior is verified.
