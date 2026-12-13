# LazyOS architecture

This document describes the current implementation, rather than the long-term
feature plan. LazyOS is an x86-64 monolithic kernel written mainly in Zig, with
assembly entry and return paths and uACPI for ACPI support. Drivers, filesystems,
memory management, and scheduling run in kernel space. Applications run in ring 3
and use a subset of the Linux x86-64 syscall ABI.

The current design uses one CPU and one schedulable task per user process.
Interrupt masking protects many shared operations; this is not an SMP locking
design. Linux ABI compatibility does not imply that every Linux syscall or flag
is supported.

## Source map

Paths below are relative to the repository root.

| Path | Responsibility |
| --- | --- |
| `kernel/src/root.zig` | Kernel module exports, common aliases, logging, and panic hook |
| `kernel/src/boot.zig` | Limine requests, boot stack, early CPU setup, and boot handoff |
| `kernel/src/main.zig` | Initialization order and startup of `/bin/shell` |
| `kernel/src/arch/` | x86-64 descriptors, interrupts, paging, CPU state, and syscall entry |
| `kernel/src/arch/syscall/` | Linux ABI argument handling and syscall implementations |
| `kernel/src/memory/` | Physical allocators, kernel heap, and user-memory validation |
| `kernel/src/proc/` | Processes, tasks, ELF loading, scheduling, and signals |
| `kernel/src/fs/` | File interfaces, Ext2, ISO9660, directory iteration, and pipes |
| `kernel/src/dev/` | TTY, input, serial, PCI, disks, partitions, and storage drivers |
| `kernel/src/acpi/` | uACPI integration and operating-system callbacks |
| `kernel/src/graphics/` | Framebuffer console, rendering, fonts, images, and UI |
| `kernel/src/debug/` | Kernel symbols and stack-trace support |
| `kernel/src/shell/` | Kernel shell, including the fallback when userland startup fails |
| `userland/shell/` | Zig userland shell |
| `userland/programs/`, `userland/libs/` | Small programs and shared-library examples |
| `build/`, `scripts/` | Build integration, image generation, and VM launch helpers |
| `root/` | Files staged into the guest root filesystem |
| `vendor/` | Third-party dependencies |

Kernel code commonly imports `@import("root")` to access modules such as
`root.proc`, `root.fs`, `root.heap`, and `root.safety`.

## Boot to userland

1. Limine loads the kernel and supplies the framebuffer, memory map, HHDM offset,
   and executable-address information through the requests in `boot.zig`.
2. The boot entry selects the kernel boot stack and enables the SSE state support
   used by the context-switch code. The boot handoff constructs `BootInfo`.
3. `main._start` initializes the console and early HAL, including the GDT, IDT,
   exception handlers, and PIC IRQ handling.
4. Physical memory allocation, kernel page tables, and the heap are initialized.
   Guard pages are added around selected regions.
5. The PIT, ACPI, input devices, and scheduler are initialized. A kernel task
   processes TTY keyboard input. PCI enumeration and disk discovery establish the
   storage path, and filesystem initialization selects the global filesystem.
6. The syscall entry mechanism is enabled. The kernel calls `scheduler.exec` to
   enter `/bin/shell`, with initial `HOME=/` and `PATH=/bin` environment entries.
   If startup fails, it falls back to the kernel shell.

The initial task represents the boot execution context. Most later tasks have an
allocated kernel stack; the initial context uses the boot stack.

## Memory management and ownership

### Physical memory and the kernel heap

[`pmem.zig`](../kernel/src/memory/pmem.zig) exposes bitmap allocators for ACPI,
kernel, and user allocations. The configured pools cover below 32 MiB,
32 MiB–1 GiB, and usable memory above 1 GiB respectively. `pmem.user()` falls back
to the kernel pool when a separate user allocator is unavailable. Actual
availability comes from the boot memory map.

The HHDM lets kernel code access a physical frame through a kernel virtual
address. Conversion helpers live in `arch/bootinfo.zig`; a process virtual address
must not be treated as a physical address for HHDM conversion.

[`LinkedList.zig`](../kernel/src/memory/LinkedList.zig) implements the heap behind
`root.heap.allocator()`. It splits and merges blocks and obtains more mapped
pages as needed. Allocation ownership follows Zig allocator conventions: a
failed remap leaves the original allocation valid, and moving an allocation
must copy its contents before freeing it.

### Address spaces

[`VirtualSpace.zig`](../kernel/src/arch/VirtualSpace.zig) owns page-table structures
and provides mapping, unmapping, permission changes, and address-space switching.
User address spaces share upper-half kernel mappings and have private lower-half
page tables. Most process mappings use 4 KiB pages. Permission preparation can
split a 2 MiB mapping when a smaller range needs different permissions.

These constants currently guide the process layout; they are not randomized:

| Region | Address or policy |
| --- | --- |
| User-space upper bound | `0x0000_8000_0000_0000`, exclusive |
| Interpreter load bias | `0x0000_4000_0000_0000` |
| Kernel-created static TLS base | `0x0000_6000_0000_0000` |
| Initial mmap search base | `0x0000_7000_0000_0000`, searching downward |
| User stack top | `0x0000_7fff_ffff_e000`; 1 MiB allocation plus a lower guard page |

[`Process.zig`](../kernel/src/proc/Process.zig) separates allocation ownership from
virtual-region descriptions:

- `regions` owns physical ranges allocated by the loader, such as ELF segments,
  the user stack, and static TLS.
- `owned_pages` tracks individual mmap and brk pages, including their virtual
  addresses, backing frames, permissions, and file-EOF markers.
- `vmem.regions` describes named virtual ranges and reservations. It is not the
  authoritative list of physical allocations.
- `VirtualSpace.copied_frames` temporarily owns frames created during a fork
  copy, until the scheduler transfers ownership into the child process.

Free each frame through exactly one owner. Process teardown releases process
allocations and then its page tables. `safeDeinit` releases the address-space
structures without also freeing caller-owned leaf frames.

### User mappings

The memory syscalls implement anonymous mappings, eager file-backed
`MAP_PRIVATE` mappings, `munmap`, `brk`, and `mprotect`. File-backed mappings copy
file bytes into private frames without changing the shared file position.
Changes to those frames are not written back to disk. Whole pages beyond file
EOF remain unmapped and have metadata used to distinguish EOF faults.

`PROT_NONE` can retain an owned backing frame while making its page non-present.
Ownership and permission code must therefore distinguish an inaccessible page
from a page with no allocation. `MAP_SHARED` and copy-on-write are not implemented.

## Tasks, processes, and scheduling

A `Task` is a schedulable execution context: saved registers, kernel stack,
SIMD state, FS base, task ID, parent ID, and state. Its optional `Process` holds
the address space, file descriptors, working directory, signal state, and memory
allocation records. Kernel tasks can run without a process.

[`scheduler.zig`](../kernel/src/proc/scheduler.zig) maintains a linked task list.
The PIT drives preemption; software interrupt `0x81` requests scheduling when a
task blocks or exits. Scheduling saves the outgoing context and restores the
next ready task's context, FS base, address space, and kernel-entry stack pointers.
An idle context runs when no task is ready.

| State | Meaning |
| --- | --- |
| `ready`, `running` | Runnable or currently executing |
| `waiting` | Waiting for a particular task to wake or exit |
| `wait_input` | Waiting for TTY input |
| `wait_io` | Waiting for an event on a resource pointer |
| `zombied` | Exited child whose exit reason has not been collected |
| `dead` | Eligible for deferred removal and resource cleanup |

`fork` eagerly copies private user memory into new frames, allocates a new kernel
stack, copies register/SIMD state, and retains shared file descriptions. The
child's saved return value is zero; the parent receives the child's ID. The
child is published to the scheduler after initialization succeeds.

`execve` builds a replacement process before committing it. It retains the task
identity and kernel stack, transfers descriptors, closes those marked
close-on-exec, preserves the working directory and signal masks, resets caught
signal dispositions, and disables the alternate signal stack. It switches to the
new address space before destroying the old process and returns into the new
entry point with fresh SIMD state.

Exit records either an exit code or a terminating signal. A child becomes a
zombie until its parent reaps it; reaping marks it dead for deferred cleanup.
Current `wait4` support targets a specific child; waiting for any child with
`pid = -1` is not implemented.

## Interrupts, syscalls, and CPU state

[`arch.s`](../kernel/src/arch/arch.s) saves machine state before entering Zig and
restores it on return. [`registers.zig`](../kernel/src/arch/registers.zig) defines
the assembly-facing `InterruptFrame` and `SyscallFrame`, plus a common `Frame`
for operations independent of the entry layout. Compile-time assertions check
sizes and offsets. Changing these layouts requires matching assembly changes.

Both interrupt and syscall entry save a 512-byte, 16-byte-aligned FXSAVE image.
Tasks retain their own SIMD state. AVX is deliberately disabled: FXSAVE/FXRSTOR
do not preserve the upper halves of YMM registers. Enabling AVX requires a new
extended-state policy, feature checks, and XSAVE/XRSTOR support.

The syscall dispatcher is [`arch/syscall.zig`](../kernel/src/arch/syscall.zig).
The syscall number arrives in RAX, arguments in RDI, RSI, RDX, R10, R8, and R9,
and the result returns in RAX. Errors use negative Linux errno values. Handler
files separate filesystem, memory, process, and signal operations.

[`memory/safety.zig`](../kernel/src/memory/safety.zig) validates user ranges against
the current process's page tables and provides bounded string/array and iovec
copying. Validate every user-supplied range with the required access, including
nested pointers. Output buffers require writable user mappings. Never rely on a
named virtual region alone to establish that a pointer is accessible.

## Files, descriptors, and storage

[`FileSystem.zig`](../kernel/src/fs/FileSystem.zig) provides a filesystem vtable,
metadata, directory handles, and iterators. Ext2 and ISO9660 implement that
interface. A working directory stores both a filesystem directory handle and an
owned absolute path; relative operations can start from that handle.

[`File.zig`](../kernel/src/fs/File.zig) provides the open-file operations used by
regular files, directories, TTYs, and pipes. Its vtable includes sequential and
optional positional reads, writes, close, iteration, and optional ioctl support.
`ioctlInfo` describes a request's payload size and access direction for pointer
validation. Directory iteration retains a pending entry when it cannot fit into
the caller's `getdents64` buffer.

Each process has 256 descriptor slots. A slot holds descriptor flags and a
pointer to a reference-counted `SharedFile`. The shared object holds the `File`,
including its position and file-status flags. Fork gives the child a separate
descriptor table referring to the same open-file descriptions. Close-on-exec is
per descriptor; nonblocking status belongs to the shared file. The last reference
closes the underlying file. Remove a descriptor from its table before releasing
that reference.

The storage path is disk drivers (AHCI SATA/SATAPI and legacy ATA/ATAPI), the disk
and partition interfaces, GPT discovery, then the filesystem implementation.
The current filesystem API exposes a selected global filesystem rather than a
general mount namespace.

### TTY and pipes

The keyboard driver feeds TTY input processing; TTY files provide standard input,
output, terminal settings, and foreground-task signal handling. Ctrl+C queues
SIGINT for the foreground task. The working directory belongs to the process,
not the TTY.

Pipes use a 4 KiB circular buffer and separate read/write endpoint objects behind
the `File` interface. Duplicated or inherited references share those endpoints.
Empty reads wait while a writer remains open; after the final writer closes,
buffered data can drain and subsequent reads return EOF. Writing without readers
produces SIGPIPE and a broken-pipe error.

I/O waiters are keyed by a resource pointer and an event. Events describe what
happened: a pipe reader waits for `.write`, and a writer waits for `.read`.
Endpoint closure wakes the relevant waiters so they can recheck their condition.
The resource must remain alive while operations still reference it.

## Signals

Signal syscall validation lives in `arch/syscall/signals.zig`; delivery and return
live in [`proc/signals.zig`](../kernel/src/proc/signals.zig). Each process stores
64 actions, a pending bitmask, a blocked bitmask, and alternate-stack settings.
A pending bit is retained while blocked. This bitmask coalesces repeated signals;
it is not a queued real-time signal implementation.

Delivery is checked on syscall return and interrupt return to user mode. The
kernel applies default/ignore behavior or builds a handler context on the user
stack or configured alternate stack. That context includes registers, the saved
mask, SIMD state, and signal information. Handler return goes through a restorer
that invokes `rt_sigreturn`.

`rt_sigreturn` copies and validates user-controlled context, checks MXCSR, and
restores CPU state through a dedicated assembly return path. User-mode CPU faults
are translated into signals; unhandled kernel faults take the kernel panic path.
Selected interrupted I/O operations support `SA_RESTART` by saving a context that
retries the syscall after the handler returns.

## Build and development boundaries

The top-level `build.zig` connects the freestanding kernel, Linux-targeted Zig
userland, C programs, shared libraries, assets, and disk-image scripts. Generated
programs go into `/bin` in the image and libraries into `/lib`; `root/` supplies
the remaining guest files. The disk contains a Limine boot partition setup, an
EFI system partition, and an Ext2 root partition. An optional conversion produces
a VirtualBox VDI.

The ELF loader maps the application and, when `PT_INTERP` is present, the musl
interpreter into the same address space. It passes application metadata through
the initial stack's auxiliary vector and starts at the interpreter entry point.
The interpreter performs symbol resolution, relocation, shared-library loading,
and dynamic TLS initialization in user space. The kernel supplies the required
file and memory syscalls. Currently the loader expects `ET_EXEC` applications
and an `ET_DYN` interpreter; this is not general PIE application support.

Useful commands:

```sh
zig build check       # Compile-check the kernel and Zig shell
zig build             # Build programs, libraries, assets, and the raw disk image
zig build run         # Build and launch QEMU
zig build -Dvdi=true  # Also produce a VirtualBox disk image
```

`zig build check` does not exercise runtime behavior or fully build the C programs
and shared libraries. Test syscall, loader, scheduler, or allocator changes in a
VM as well. Use disposable image copies for destructive and malformed-input
tests. Keep reusable test sources in the repository rather than depending on
temporary files under `/tmp`.

When changing a subsystem, preserve its ownership and entry-path contracts:
initialize fallible resources before publishing tasks or replacing a process,
unwind partial allocations on failure, and save/restore the previous interrupt
state around protected updates. Disabling interrupts only protects execution on
the current CPU; adding SMP requires revisiting these assumptions.
