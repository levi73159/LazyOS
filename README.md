# LazyOS - an Operating System Kernel wrtiten in zig

![Status](https://img.shields.io/badge/status-development-yellow)

<p align="center">
  <img src="screenshots/lazyos-boot.png" width="700">
</p>

A small x86_64 operating system written in Zig.

LazyOS is a hobby operating system built from scratch to learn about
computer architecture, kernels, memory management, and low-level programming.

## Features

- x86_64 kernel
- Limine bootloader support
- Physical memory manager
- Virtual memory paging
- Kernel heap allocator
- Interrupt handling (IDT)
- GDT setup
- Task scheduler
- Multitasking support
- Custom kernel panic system
- Zig-based kernel development
- Shared library support for userland programs
- Filesystem support (ext2, ISO9660)
- Userland shell with basic gnu utilities

## Screenshots

![LazyOS Boot](screenshots/lazyos-boot.png)
![LazyOS Program Run](screenshots/programrunning.png)

## Goals

The goal of LazyOS is to understand how modern operating systems work by
implementing core functionality from the ground up.

Some areas being explored:

- How CPUs execute code
- Memory management
- Hardware interaction
- Scheduling
- Kernel design
- Low-level software development

## Requirements

- Zig 0.17.1+
- QEMU
- Limine

**Note:** Additional dependencies may be required depending on your system.
If you find missing requirements, please open an issue or pull request.

## Setup

The setup is quite straighfoward, just requires running and installing the correct tools and building.

1. Clone the repoistory: `git clone https://github.com/levi73159/LazyOS.git`
2. Init submodules: `git submodule update --init --recursive`
3. Make sure you have zig 0.17.1 installed, I like to use zvm for installing zig and it's zls. with zvm it just `zvm i 0.17.1 --zls`
4. Run `./scripts/install-deps.sh` to install required deps. Notice this does not install zig. (IF ANY DEPS ARE MISSING OPEN A ISSUE)
5. Build the limine bootloader: `make -C limine`
6. Then you will be able to build with `zig build` and run with `zig build run`

## Building

```bash
zig build
```

## Running

`zig build` produces `zig-out/bin/lazyos.img`. Use `zig build -Dvdi=true`
to also produce `zig-out/bin/lazyos.vdi`, which can be attached as a VirtualBox virtual hard disk.

Use `zig build -Dvdi=true -Dpreserve-uuid=true` to keep the existing installed
VDI's UUID, so VirtualBox keeps its disk attachment after rebuilding. This option
requires Python 3. If no VDI exists yet, a new UUID is generated. Power off the VM
before rebuilding its disk. Rebuilding replaces the disk contents, including guest changes;
use this with a standalone disk without VirtualBox snapshots.

Run LazyOS using QEMU:

```bash
zig build run
```

## Architecture

LazyOS currently only supports:

```yaml
Architecture: x86_64
Bootloader: Limine
Language: Zig
Environment: Virtual Machine (bare metal being tested)
```

## Current Progress

See [ROADMAP.md](ROADMAP.md) for a detailed roadmap of the project.

## Techincal Details

See [ARCHITECTURE.md](ARCHITECTURE.md) for a detailed description of the kernel architecture and design decisions.

## License

This project is licensed under the MIT License. See [LICENSE](LICENSE) for details.
