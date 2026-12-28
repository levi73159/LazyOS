#!/usr/bin/env bash
# Install host dependencies for building and running LazyOS.
# Supports Debian/Ubuntu (apt), Arch (pacman + AUR), Fedora (dnf),
# and openSUSE (zypper; musl and genext2fs may need additional repositories).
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

install_zypper() {
  echo ">> Installing packages with zypper..."
  $SUDO zypper --non-interactive install \
    git gcc make binutils linux-glibc-devel \
    autoconf automake gettext-tools bison gperf m4 makeinfo texinfo \
    patch perl gzip tar wget xz \
    nasm mtools dosfstools parted gptfdisk xorriso ImageMagick \
    qemu-x86 qemu-ui-sdl qemu-ovmf-x86_64 gdb

  # These are not available in every openSUSE release's standard repositories.
  # Use only repositories already configured by the user.
  local extra_packages=()
  if ! command -v musl-gcc >/dev/null 2>&1; then
    extra_packages+=(musl-gcc musl-devel musl-libc-static)
  fi
  if ! command -v genext2fs >/dev/null 2>&1; then
    extra_packages+=(genext2fs)
  fi
  if [ "${#extra_packages[@]}" -gt 0 ]; then
    if ! $SUDO zypper --non-interactive install "${extra_packages[@]}"; then
      echo "!! musl-gcc (with musl development files) and genext2fs are required." >&2
      echo "!! Install them manually or configure a trusted repository for your openSUSE release, then rerun this script." >&2
      echo "!! No additional repositories were added. See DEPENDENCIES.md." >&2
      return 1
    fi
  fi
  # Older ImageMagick packages may provide convert instead of magick.
  if ! command -v magick >/dev/null 2>&1 && command -v convert >/dev/null 2>&1; then
    echo ">> Adding 'magick' shim -> convert"
    $SUDO ln -sf "$(command -v convert)" /usr/local/bin/magick
  fi
}

if command -v apt-get >/dev/null 2>&1; then
  install_apt
elif command -v pacman >/dev/null 2>&1; then
  install_arch
elif command -v zypper >/dev/null 2>&1; then
  install_zypper
elif command -v dnf >/dev/null 2>&1; then
  install_dnf
else
  echo "Unsupported distro: need apt-get, pacman, zypper, or dnf." >&2
  exit 1
fi

cat <<'EOF'

Host packages installed.

Next steps:
  zvm i 0.17.1 --zls
  git submodule update --init --recursive
  make -C limine
  zig build run

Note: if u use the -Dvdi=true and -Dpreserve-uuid=true. flags you will need to install the packages for img to vdi tranlation and python, which are not installed by default.
The packages are: python3 and qemu-img
EOF
