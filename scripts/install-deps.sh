#!/usr/bin/env bash
# Install host dependencies for building and running LazyOS.
# Supports Debian/Ubuntu (apt), Arch (pacman + AUR), and Fedora (dnf).
#
set -euo pipefail

SUDO=""
if [ "$(id -u)" -ne 0 ]; then SUDO="sudo"; fi

# Include Coreutils bootstrap prerequisites for a fresh recursive checkout,
# plus QEMU's graphical display, debugging, and optional VDI tools.

install_apt() {
  echo ">> Installing packages with apt..."
  $SUDO apt-get update
  $SUDO apt-get install -y \
    git build-essential binutils linux-libc-dev \
    autoconf automake autopoint gettext bison gperf m4 texinfo \
    patch perl gzip tar wget xz-utils \
    nasm musl-tools mtools dosfstools genext2fs parted gdisk xorriso imagemagick \
    qemu-system-x86 qemu-system-gui qemu-utils ovmf gdb python3
  # ImageMagick 6 ships `convert` but the build scripts call `magick`.
  if ! command -v magick >/dev/null 2>&1 && command -v convert >/dev/null 2>&1; then
    echo ">> Adding 'magick' shim -> convert"
    $SUDO ln -sf "$(command -v convert)" /usr/local/bin/magick
  fi
}

install_arch() {
  echo ">> Installing packages with pacman..."
  $SUDO pacman -S --needed --noconfirm \
    git base-devel linux-api-headers \
    autoconf automake gettext bison gperf m4 texinfo patch perl gzip tar wget xz \
    nasm musl mtools dosfstools parted gptfdisk libisoburn imagemagick \
    qemu-system-x86 qemu-desktop qemu-img edk2-ovmf gdb python
  # genext2fs is in the AUR.
  if command -v yay >/dev/null 2>&1; then
    yay -S --needed --noconfirm genext2fs
  elif command -v paru >/dev/null 2>&1; then
    paru -S --needed --noconfirm genext2fs
  else
    echo "!! genext2fs is in the AUR; install it with an AUR helper (yay/paru) or manually." >&2
  fi
}

install_dnf() {
  echo ">> Installing packages with dnf..."
  $SUDO dnf install -y \
    git gcc make binutils kernel-headers \
    autoconf automake gettext gettext-devel bison gperf m4 texinfo texinfo-tex \
    patch perl gzip tar wget xz \
    nasm musl-gcc musl-devel musl-libc-static \
    mtools dosfstools genext2fs xorriso ImageMagick \
    qemu-system-x86 qemu-ui-sdl edk2-ovmf gdisk parted gdb 
}

if command -v apt-get >/dev/null 2>&1; then
  install_apt
elif command -v pacman >/dev/null 2>&1; then
  install_arch
elif command -v dnf >/dev/null 2>&1; then
  install_dnf
else
  echo "Unsupported distro: need apt-get, pacman, or dnf." >&2
  exit 1
fi

cat <<'EOF'

Host packages installed.

Next steps:
  zvm i 0.17.1 --zls  # or put zig 0.16.0 on your PATH
  git submodule update --init --recursive
  make -C limine
  zig build run

Note: if u use the -Dvdi=true and -Dpreserve-uuid=true. flags you will need to install the packages for img to vdi tranlation and python, which are not installed by default.
The packages are: python3 and qemu-img
EOF
