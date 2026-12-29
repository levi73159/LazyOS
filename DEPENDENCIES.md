# Dependencies

Everything needed to build and run LazyOS on a fresh Linux host.

You can install everything automatically with [`scripts/install-deps.sh`](scripts/install-deps.sh)
(supports `apt`, `pacman` with `yay`/`paru`, Fedora `dnf`, and openSUSE `zypper`),
or follow the manual steps below. See the openSUSE repository prerequisites below.
The lists include Coreutils bootstrap tools for a fresh checkout, QEMU graphical
support, GDB, and the optional VDI conversion tools. Zig is installed separately.

## Toolchain

- **Zig 0.17.1** — exact version. Get it via [zvm](https://github.com/tristanisham/zvm) (`zvm install 0.17.1`) or download from <https://ziglang.org/download> and put it on your `PATH`. (Distro `zig` packages track the latest release and usually won't be 0.17.1.)

## Host packages

### Debian / Ubuntu (apt)

```sh
sudo apt-get update
sudo apt-get install -y \
  git build-essential binutils linux-libc-dev \
  autoconf automake autopoint gettext bison gperf m4 texinfo \
  patch perl gzip tar wget xz-utils \
  nasm musl-tools mtools dosfstools genext2fs parted gdisk xorriso imagemagick \
  qemu-system-x86 qemu-system-gui qemu-utils ovmf gdb python3
```

### Arch (pacman / yay)

`genext2fs` lives in the AUR, so install it with an AUR helper (`yay`/`paru`); the rest are in the official repos.

```sh
# official repos
sudo pacman -S --needed \
  git base-devel linux-api-headers \
  autoconf automake gettext bison gperf m4 texinfo patch perl gzip tar wget xz \
  nasm musl mtools dosfstools parted gptfdisk libisoburn imagemagick \
  qemu-system-x86 qemu-desktop qemu-img edk2-ovmf gdb python
# AUR
yay -S --needed genext2fs
```

### Fedora (dnf)

```sh
sudo dnf install -y \
  git gcc make binutils kernel-headers \
  autoconf automake gettext gettext-devel bison gperf m4 texinfo texinfo-tex \
  patch perl gzip tar wget xz \
  nasm musl-gcc musl-devel musl-libc-static \
  mtools dosfstools genext2fs xorriso ImageMagick \
  qemu-system-x86 qemu-ui-sdl qemu-img edk2-ovmf gdisk parted gdb python3
```

### openSUSE (zypper)

```sh
sudo zypper --non-interactive install \
  git gcc make binutils linux-glibc-devel \
  autoconf automake gettext-tools bison gperf m4 makeinfo texinfo \
  patch perl gzip tar wget xz \
  nasm mtools dosfstools parted gptfdisk xorriso ImageMagick \
  qemu-x86 qemu-ui-sdl qemu-ovmf-x86_64 gdb
```

`musl-gcc`, musl headers/libraries, and `genext2fs` are also required. They may
need an additional repository matching your openSUSE release or a manual
installation; they are absent from the official Tumbleweed OSS x86_64 package
index checked when this support was added. The installer attempts to install
`musl-gcc musl-devel musl-libc-static` and `genext2fs` from your configured
repositories when their commands are missing, and stops with an explanation
if that fails. It never adds repositories automatically. An existing custom
musl installation must include its development headers and libraries.

openSUSE supplies `autopoint` through `gettext-tools`, `makeinfo` through its
own package, and `texi2pdf` through `texinfo`. See the
[official package index](https://download.opensuse.org/tumbleweed/repo/oss/x86_64/)
and [openSUSE firmware documentation](https://doc.opensuse.org/documentation/leap/virtualization/html/book-virtualization/cha-vt-installation.html).
For optional VDI output, install `qemu-tools` (`qemu-img`) and `python3`.
The QEMU firmware path still needs adjustment for openSUSE as described below.
This branch has been checked with mocked package managers, not a clean
openSUSE installation.

Coreutils runs `./bootstrap` when `configure` is absent. Its prerequisites are
listed in `vendor/coreutils/bootstrap.conf`, including `makeinfo` and `texi2pdf`.
Fedora supplies these through `texinfo` and `texinfo-tex`; `gettext-devel` pulls
in `autopoint`. Debian/Ubuntu and Arch supply `texi2pdf` through `texinfo`.
Linux UAPI headers are needed by `scripts/build_coreutils.sh`; these are
`linux-libc-dev` on Debian/Ubuntu, `linux-api-headers` on Arch, and
`kernel-headers` on Fedora.

### Package reference

| Debian/Ubuntu      | Arch              | Used for |
| ------------------ | ----------------- | -------- |
| `nasm`             | `nasm`            | assembling userland programs |
| `musl-tools`       | `musl`            | `musl-gcc` for building C userland programs |
| `mtools`           | `mtools`          | building the FAT EFI system partition (`boot.fat`) |
| `dosfstools`       | `dosfstools`      | `mkfs.fat` for the EFI partition |
| `parted`           | `parted`          | creating the disk image's GPT partitions |
| `gdisk`            | `gptfdisk`        | `sgdisk` for repairing the backup GPT header |
| `binutils`         | `binutils`        | `ld`, `readelf`, and `objdump` |
| `genext2fs`        | `genext2fs` (AUR) | building the ext2 root filesystem (`root.ext2`) |
| `xorriso`          | `libisoburn`      | ISO tooling retained in setup; unused by the current raw-image build |
| `imagemagick`      | `imagemagick`     | converting `assets/*.png` UI assets to `.tga` |
| `qemu-system-x86`  | `qemu-system-x86` | running the OS (`zig build run`) |
| `qemu-system-gui`  | `qemu-desktop`    | graphical display, including the default SDL backend |
| `gdb`              | `gdb`             | `zig build debug` |
| `qemu-utils`       | `qemu-img`        | optional VDI conversion (`-Dvdi=true`) |
| `python3`          | `python`          | optional VDI UUID preservation (`-Dpreserve-uuid=true`) |
| `ovmf`             | `edk2-ovmf`       | UEFI firmware for QEMU (we boot via OVMF, not BIOS) |

> Note: ImageMagick **6** (common on Ubuntu) only ships `convert`, but the build
> scripts call `magick`. ImageMagick 7 (Arch) ships `magick` directly. If `magick`
> is missing, add a shim:
> ```sh
> sudo ln -sf "$(command -v convert)" /usr/local/bin/magick
> ```

## Submodules and limine

```sh
git submodule update --init --recursive   # includes limine, uACPI, and Coreutils
make -C limine                            # build the host `limine` binary
```

## Build & run

```sh
zig build              # build kernel + zig-out/bin/lazyos.img
zig build -Dvdi=true    # also build zig-out/bin/lazyos.vdi
zig build make-image   # build the disk image
```

Run under QEMU with the OVMF (UEFI) firmware; the kernel logs to COM1:

```sh
cp /usr/share/OVMF/OVMF_VARS_4M.fd /tmp/ovmf_vars.fd   # Arch: /usr/share/edk2/x64/OVMF_VARS.4m.fd
qemu-system-x86_64 \
  -drive if=pflash,format=raw,unit=0,file=/usr/share/OVMF/OVMF_CODE_4M.fd,readonly=on \
  -drive if=pflash,format=raw,unit=1,file=/tmp/ovmf_vars.fd \
  -drive format=raw,file=zig-out/bin/lazyos.img \
  -machine q35 -cpu max -serial stdio
```

> OVMF firmware paths differ by distro. Debian/Ubuntu: `/usr/share/OVMF/OVMF_CODE_4M.fd`
> and `OVMF_VARS_4M.fd`. Arch (`edk2-ovmf`): `/usr/share/edk2/x64/OVMF_CODE.4m.fd`
> NOTE: it might be different for you!

`zig build run` wraps QEMU as well (see `build/qemu.build.zig`).
Its firmware path and the one in `scripts/debug.sh` are currently hardcoded;
adjust them for your distro before running. The default `q35,accel=kvm` and
`-cpu host` configuration also requires access to `/dev/kvm`.
